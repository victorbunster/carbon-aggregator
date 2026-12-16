-- =============================================================================
-- Carbon Aggregator: public read-only API, version 1 (stage 4)
--
-- Supabase's REST API (PostgREST) serves this schema. Clients use only these
-- views and functions; the tables in public are no longer exposed, so they can
-- change without breaking clients. Documentation: docs/api.md.
--
--   Logical endpoint                       Supabase REST URL
--   GET /materials                         /rest/v1/rpc/search_materials
--   GET /materials/{id}/datasets           /rest/v1/rpc/material_datasets?material_id={id}
--   GET /materials/{id}/products           /rest/v1/rpc/material_products?material_id={id}
--   GET /materials/{id}/factor             /rest/v1/rpc/material_factor?material_id={id}
--   reference lists                        /rest/v1/materials, /datasets, /categories,
--                                          /geographies, /gwp_indicators,
--                                          /lifecycle_modules, /source_types
--
-- Versioning: changes to api_v1 are additive only (new views, functions,
-- columns or optional parameters). Anything else goes in a new schema, api_v2.
--
-- Access: the views run with their owner's privileges and the functions are
-- SECURITY DEFINER with an empty search_path, so the API roles (anon,
-- authenticated) need no privileges on the underlying tables. Nothing here
-- writes data.
-- =============================================================================

CREATE SCHEMA api_v1;
COMMENT ON SCHEMA api_v1 IS 'Carbon Aggregator public read-only API, version 1. Documentation: docs/api.md';

-- Internal helpers, not exposed.
CREATE SCHEMA api_internal;
COMMENT ON SCHEMA api_internal IS 'Internal helpers for api_v1 (not exposed).';

-- Raises an error that PostgREST returns with the given HTTP status and a
-- JSON body {code, message, details, hint}.
CREATE FUNCTION api_internal.raise_http(p_status integer, p_code text, p_message text,
                                        p_details text DEFAULT NULL, p_hint text DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
    RAISE SQLSTATE 'PGRST' USING
        MESSAGE = json_build_object('code', p_code, 'message', p_message,
                                    'details', p_details, 'hint', p_hint)::text,
        DETAIL  = json_build_object('status', p_status, 'headers', json_build_object())::text;
END
$$;

-- Converts the selection engine's errors into HTTP errors:
-- 22023 (invalid parameter) -> 400, P0002 (not found) -> 404.
CREATE FUNCTION api_internal.raise_from(p_sqlstate text, p_message text, p_detail text, p_hint text)
RETURNS void
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
    IF p_sqlstate = 'P0002' THEN
        PERFORM api_internal.raise_http(404, 'not_found', p_message, nullif(p_detail, ''), nullif(p_hint, ''));
    ELSIF p_sqlstate = '22023' THEN
        PERFORM api_internal.raise_http(400, 'invalid_parameter', p_message, nullif(p_detail, ''), nullif(p_hint, ''));
    ELSE
        RAISE EXCEPTION USING ERRCODE = p_sqlstate, MESSAGE = p_message,
                              DETAIL = coalesce(p_detail, ''), HINT = coalesce(p_hint, '');
    END IF;
END
$$;

-- -----------------------------------------------------------------------------
-- Reference lists
-- -----------------------------------------------------------------------------
CREATE VIEW api_v1.geographies AS
SELECT code, name, parent_code, is_australian
FROM public.geography;

CREATE VIEW api_v1.gwp_indicators AS
SELECT code, name, includes_biogenic, description
FROM public.gwp_indicator;

CREATE VIEW api_v1.lifecycle_modules AS
SELECT code, stage, name, sort_order
FROM public.lifecycle_module;

CREATE VIEW api_v1.source_types AS
SELECT code, name, priority_rank, description
FROM public.source_type;

CREATE VIEW api_v1.categories AS
WITH RECURSIVE tree AS (
    SELECT id, parent_id, name, description, name AS path, 1 AS depth
    FROM public.material_category
    WHERE parent_id IS NULL
    UNION ALL
    SELECT c.id, c.parent_id, c.name, c.description, t.path || ' > ' || c.name, t.depth + 1
    FROM public.material_category c
    JOIN tree t ON c.parent_id = t.id
)
SELECT id, parent_id, name, description, path, depth
FROM tree;

-- -----------------------------------------------------------------------------
-- Materials
-- -----------------------------------------------------------------------------
CREATE VIEW api_v1.materials AS
SELECT m.id,
       m.name,
       m.description,
       m.category_id,
       cat.name AS category_name,
       cat.path AS category_path,
       m.functional_unit,
       (SELECT count(*) FROM public.carbon_coefficient c
        WHERE c.material_id = m.id AND c.status = 'active') AS dataset_count,
       (SELECT count(*) FROM public.carbon_coefficient c
        WHERE c.material_id = m.id AND c.status = 'active' AND c.product_id IS NOT NULL) AS product_dataset_count
FROM public.material m
JOIN api_v1.categories cat ON cat.id = m.category_id;

-- -----------------------------------------------------------------------------
-- Datasets: one flat row per carbon coefficient, all statuses.
-- These field names are used by every endpoint that returns datasets.
-- -----------------------------------------------------------------------------
CREATE VIEW api_v1.datasets AS
SELECT c.id                              AS coefficient_id,
       c.status,
       m.id                              AS material_id,
       m.name                            AS material_name,
       p.id                              AS product_id,
       p.name                            AS product_name,
       p.product_code,
       mf.id                             AS manufacturer_id,
       mf.name                           AS manufacturer_name,
       c.product_id IS NOT NULL          AS is_product_specific,
       c.data_specificity,
       -- normalised value: kgCO2e per one functional unit of the material
       c.gwp_value,
       'kgCO2e/' || c.unit               AS gwp_unit,
       c.unit,
       -- value exactly as declared by the source
       c.declared_value,
       c.declared_value_unit,
       c.declared_quantity,
       c.declared_unit,
       c.normalisation_note,
       c.gwp_indicator,
       c.characterisation_method,
       c.system_boundary,
       mods.modules,
       c.geography_code,
       g.name                            AS geography_name,
       g.is_australian,
       -- provenance
       st.code                           AS source_type,
       st.priority_rank                  AS source_priority,
       ds.id                             AS data_source_id,
       ds.name                           AS data_source_name,
       ds.publisher,
       d.id                              AS source_document_id,
       d.external_id                     AS source_identifier,
       d.title                           AS document_title,
       d.version                         AS dataset_version,
       d.standard,
       d.pcr,
       d.third_party_verified,
       d.publication_date,
       d.valid_from,
       d.valid_until,
       coalesce(c.source_url, d.url)     AS source_url,
       c.source_record_id,
       c.source_record_name,
       d.retrieved_at,
       c.source_attributes,
       d.source_attributes               AS document_attributes,
       -- licensing
       ds.licence,
       ds.redistribution,
       false                             AS value_withheld,   -- stage 5 withholds values that may not be redistributed
       NULL::text                        AS withheld_reason
FROM public.carbon_coefficient c
JOIN public.material          m  ON m.id = c.material_id
LEFT JOIN public.product      p  ON p.id = c.product_id
LEFT JOIN public.manufacturer mf ON mf.id = p.manufacturer_id
JOIN public.source_document   d  ON d.id = c.source_document_id
JOIN public.data_source       ds ON ds.id = d.data_source_id
JOIN public.source_type       st ON st.code = ds.source_type
JOIN public.geography         g  ON g.code = c.geography_code
LEFT JOIN LATERAL (
    SELECT array_agg(cm.module_code ORDER BY lm.sort_order) AS modules
    FROM public.carbon_coefficient_module cm
    JOIN public.lifecycle_module lm ON lm.code = cm.module_code
    WHERE cm.coefficient_id = c.id
) mods ON true;

-- -----------------------------------------------------------------------------
-- GET /materials: search materials
--   q                text search on name and description (all words must match)
--   category         category id; includes its subcategories
--   functional_unit  kg, m3 or m2
-- -----------------------------------------------------------------------------
CREATE FUNCTION api_v1.search_materials(
    q                text DEFAULT NULL,
    category         text DEFAULT NULL,
    functional_unit  text DEFAULT NULL
) RETURNS SETOF api_v1.materials
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    IF search_materials.category IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM public.material_category WHERE id = search_materials.category) THEN
        PERFORM api_internal.raise_http(400, 'invalid_parameter', 'Unknown category: ' || search_materials.category,
                                        'parameter: category', 'List categories at /rest/v1/categories.');
    END IF;
    IF search_materials.functional_unit IS NOT NULL AND search_materials.functional_unit NOT IN ('kg', 'm3', 'm2') THEN
        PERFORM api_internal.raise_http(400, 'invalid_parameter', 'Unknown functional unit: ' || search_materials.functional_unit,
                                        'parameter: functional_unit', 'Valid units: kg, m3, m2.');
    END IF;

    RETURN QUERY
    WITH RECURSIVE cats AS (
        SELECT id FROM public.material_category WHERE id = search_materials.category
        UNION ALL
        SELECT c.id FROM public.material_category c JOIN cats ON c.parent_id = cats.id
    )
    SELECT mt.*
    FROM api_v1.materials mt
    WHERE (search_materials.category IS NULL OR mt.category_id IN (SELECT id FROM cats))
      AND (search_materials.functional_unit IS NULL OR mt.functional_unit = search_materials.functional_unit)
      AND (search_materials.q IS NULL OR btrim(search_materials.q) = ''
           OR to_tsvector('english', mt.name || ' ' || coalesce(mt.description, ''))
              @@ websearch_to_tsquery('english', search_materials.q)
           OR mt.name ILIKE '%' || btrim(search_materials.q) || '%')
    ORDER BY mt.name;
END
$$;

-- -----------------------------------------------------------------------------
-- GET /materials/{id}/datasets: every dataset of a material
--   geography              geography code, exact match (e.g. AU, AU-VIC, GLO)
--   australian_only        only datasets for Australia or its states
--   indicator              GWP indicator code
--   source_type            EPD, PCF, NABERS, AUSLCI or CUSTOM
--   product_specific_only  only datasets for a specific product
--   valid_on               only datasets whose document is valid on this date
-- -----------------------------------------------------------------------------
CREATE FUNCTION api_v1.material_datasets(
    material_id            text,
    geography              text    DEFAULT NULL,
    australian_only        boolean DEFAULT false,
    indicator              text    DEFAULT NULL,
    source_type            text    DEFAULT NULL,
    product_specific_only  boolean DEFAULT false,
    valid_on               date    DEFAULT NULL
) RETURNS SETOF api_v1.datasets
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM public.material WHERE id = material_datasets.material_id) THEN
        PERFORM api_internal.raise_http(404, 'not_found', 'Unknown material: ' || coalesce(material_datasets.material_id, 'null'),
                                        'parameter: material_id');
    END IF;
    IF material_datasets.geography IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM public.geography WHERE code = material_datasets.geography) THEN
        PERFORM api_internal.raise_http(400, 'invalid_parameter', 'Unknown geography: ' || material_datasets.geography,
                                        'parameter: geography', 'List geographies at /rest/v1/geographies.');
    END IF;
    IF material_datasets.indicator IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM public.gwp_indicator WHERE code = material_datasets.indicator) THEN
        PERFORM api_internal.raise_http(400, 'invalid_parameter', 'Unknown GWP indicator: ' || material_datasets.indicator,
                                        'parameter: indicator', 'List indicators at /rest/v1/gwp_indicators.');
    END IF;
    IF material_datasets.source_type IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM public.source_type WHERE code = material_datasets.source_type) THEN
        PERFORM api_internal.raise_http(400, 'invalid_parameter', 'Unknown source type: ' || material_datasets.source_type,
                                        'parameter: source_type', 'List source types at /rest/v1/source_types.');
    END IF;

    RETURN QUERY
    SELECT d.*
    FROM api_v1.datasets d
    WHERE d.material_id = material_datasets.material_id
      AND (material_datasets.geography IS NULL OR d.geography_code = material_datasets.geography)
      AND (NOT material_datasets.australian_only OR d.is_australian)
      AND (material_datasets.indicator IS NULL OR d.gwp_indicator = material_datasets.indicator)
      AND (material_datasets.source_type IS NULL OR d.source_type = material_datasets.source_type)
      AND (NOT material_datasets.product_specific_only OR d.is_product_specific)
      AND (material_datasets.valid_on IS NULL
           OR ((d.valid_from IS NULL OR d.valid_from <= material_datasets.valid_on)
               AND (d.valid_until IS NULL OR d.valid_until >= material_datasets.valid_on)))
    ORDER BY d.status = 'active' DESC, d.source_priority, d.is_australian DESC, d.geography_code,
             d.gwp_indicator, d.coefficient_id;
END
$$;

-- -----------------------------------------------------------------------------
-- GET /materials/{id}/products: product-specific options (EPDs, PCFs) for a
-- project context, with compatibility, rank and the default selection.
-- Context parameters are the same as for /factor.
-- -----------------------------------------------------------------------------
CREATE TYPE api_v1.product_option AS (
    coefficient_id        text,
    product_id            text,
    product_name          text,
    product_code          text,
    manufacturer_id       text,
    manufacturer_name     text,
    source_type           text,
    source_identifier     text,
    dataset_version       text,
    publication_date      date,
    valid_until           date,
    gwp_value             numeric,
    gwp_unit              text,
    gwp_indicator         text,
    modules               text[],
    geography_code        text,
    is_australian         boolean,
    source_url            text,
    value_withheld        boolean,
    is_compatible         boolean,
    exclusion_reasons     text[],
    rank                  integer,
    is_default_selection  boolean
);

CREATE FUNCTION api_v1.material_products(
    material_id           text,
    location              text    DEFAULT 'AU',
    assessment_date       date    DEFAULT current_date,
    indicator             text    DEFAULT 'GWP-total',
    modules               text    DEFAULT 'A1-A3',
    allow_non_australian  boolean DEFAULT true
) RETURNS SETOF api_v1.product_option
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_state text; v_msg text; v_detail text; v_hint text;
BEGIN
    RETURN QUERY
    SELECT d.coefficient_id, d.product_id, d.product_name, d.product_code, d.manufacturer_id, d.manufacturer_name,
           d.source_type, d.source_identifier, d.dataset_version, d.publication_date, d.valid_until,
           d.gwp_value, d.gwp_unit, d.gwp_indicator, d.modules, d.geography_code, d.is_australian,
           d.source_url, d.value_withheld,
           c.is_eligible, c.exclusion_reasons, c.rank, c.is_default_selection
    FROM selection.candidates(
             material_products.material_id, material_products.location, material_products.assessment_date,
             material_products.indicator, selection.parse_modules(material_products.modules),
             material_products.allow_non_australian) c
    JOIN api_v1.datasets d ON d.coefficient_id = c.coefficient_id
    WHERE c.is_product_specific
    ORDER BY c.rank NULLS LAST, d.manufacturer_name, d.product_name, d.coefficient_id;
EXCEPTION
    WHEN SQLSTATE '22023' OR SQLSTATE 'P0002' THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT,
                                v_detail = PG_EXCEPTION_DETAIL, v_hint = PG_EXCEPTION_HINT;
        PERFORM api_internal.raise_from(v_state, v_msg, v_detail, v_hint);
END
$$;

-- -----------------------------------------------------------------------------
-- GET /materials/{id}/factor: the selected coefficient
--   location              AU or a state or territory code (default AU)
--   assessment_date       date the value must be valid on (default today)
--   indicator             GWP indicator (default GWP-total)
--   modules               e.g. A1-A3 (default), C1-C4, A1-A3,D
--   allow_non_australian  allow GLO / RoW fallback data (default true)
--   product_id            designer's chosen product (optional)
--   coefficient_id        designer's chosen dataset (optional)
--   unit                  return the value per this unit (default: the
--                         material's functional unit; kg materials accept t)
-- Returns the selection engine's output with the selected dataset in "selected".
-- -----------------------------------------------------------------------------
CREATE FUNCTION api_v1.material_factor(
    material_id           text,
    location              text    DEFAULT 'AU',
    assessment_date       date    DEFAULT current_date,
    indicator             text    DEFAULT 'GWP-total',
    modules               text    DEFAULT 'A1-A3',
    allow_non_australian  boolean DEFAULT true,
    product_id            text    DEFAULT NULL,
    coefficient_id        text    DEFAULT NULL,
    unit                  text    DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_result   jsonb;
    v_selected jsonb;
    v_factor   numeric;
    v_unit     text;
    v_state text; v_msg text; v_detail text; v_hint text;
BEGIN
    v_result := selection.select_coefficient(
        material_factor.material_id, material_factor.location, material_factor.assessment_date,
        material_factor.indicator, selection.parse_modules(material_factor.modules),
        material_factor.allow_non_australian, material_factor.product_id, material_factor.coefficient_id,
        material_factor.unit);

    IF v_result ->> 'coefficient_id' IS NOT NULL THEN
        v_factor := (v_result ->> 'unit_conversion_factor')::numeric;
        v_unit := v_result ->> 'unit';
        SELECT to_jsonb(d) || jsonb_build_object(
                   'gwp_value', CASE WHEN d.value_withheld THEN NULL ELSE trim_scale(d.gwp_value * v_factor) END,
                   'gwp_unit', 'kgCO2e/' || v_unit,
                   'unit', v_unit)
        INTO v_selected
        FROM api_v1.datasets d
        WHERE d.coefficient_id = v_result ->> 'coefficient_id';
    END IF;

    RETURN (v_result - 'coefficient_id') || jsonb_build_object('selected', v_selected);
EXCEPTION
    WHEN SQLSTATE '22023' OR SQLSTATE 'P0002' THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT,
                                v_detail = PG_EXCEPTION_DETAIL, v_hint = PG_EXCEPTION_HINT;
        PERFORM api_internal.raise_from(v_state, v_msg, v_detail, v_hint);
        RETURN NULL;  -- not reached
END
$$;

-- -----------------------------------------------------------------------------
-- Descriptions (shown in the API's OpenAPI description and the dashboard)
-- -----------------------------------------------------------------------------
COMMENT ON VIEW api_v1.materials IS 'Materials with category path, functional unit and counts of active datasets.';
COMMENT ON VIEW api_v1.datasets IS 'Every carbon dataset (all statuses), one flat row each, with value, scope and provenance.';
COMMENT ON VIEW api_v1.categories IS 'Material classification tree with full paths.';
COMMENT ON VIEW api_v1.geographies IS 'Geography codes: AU, its states and territories, GLO and RoW.';
COMMENT ON VIEW api_v1.gwp_indicators IS 'GWP indicator codes. Values for different indicators are not comparable.';
COMMENT ON VIEW api_v1.lifecycle_modules IS 'EN 15804 life-cycle modules A1 to D.';
COMMENT ON VIEW api_v1.source_types IS 'Source types and their priority in the selection rules (1 = highest).';
COMMENT ON FUNCTION api_v1.search_materials IS 'GET /materials: search materials by text, category (with subcategories) and functional unit.';
COMMENT ON FUNCTION api_v1.material_datasets IS 'GET /materials/{id}/datasets: every dataset of a material, with optional filters.';
COMMENT ON FUNCTION api_v1.material_products IS 'GET /materials/{id}/products: product-specific options (EPDs, PCFs) with compatibility and rank.';
COMMENT ON FUNCTION api_v1.material_factor IS 'GET /materials/{id}/factor: the selected coefficient for a project context, or the designer''s choice.';

-- -----------------------------------------------------------------------------
-- Privileges
-- -----------------------------------------------------------------------------
REVOKE ALL ON SCHEMA api_internal FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA api_internal FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon')
       AND EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
        -- the API: read the views, call the functions
        GRANT USAGE ON SCHEMA api_v1 TO anon, authenticated;
        GRANT SELECT ON ALL TABLES IN SCHEMA api_v1 TO anon, authenticated;
        GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA api_v1 TO anon, authenticated;
        -- the tables: no longer reachable by API roles in any way
        REVOKE ALL ON ALL TABLES IN SCHEMA public FROM anon, authenticated;
        ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM anon, authenticated;
    END IF;
END
$$;
