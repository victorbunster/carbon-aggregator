-- =============================================================================
-- Carbon Aggregator: publication rules (stage 5)
--
-- The registry stores every dataset it knows of, but publishes a value only if
-- its source's terms allow it. The terms of each source are reviewed in
-- docs/licensing/source-register.md and recorded in data_source:
--
--   redistribution  allowed     values are published
--                   restricted  listed, but its values are not served
--                   unknown     the terms are not yet established (the default)
--   licence         the licence or terms, in words
--   attribution     text the licence requires users to show (new column)
--
-- For restricted and unknown sources the dataset and its provenance stay
-- visible in the API, but the value is withheld:
--   * api_v1.datasets returns gwp_value, declared_value, normalisation_note and
--     source_attributes as NULL, with value_withheld = true and a reason;
--   * the selection engine never selects a withheld value (new check
--     value_withheld; rule version 1.1), and a designer's choice of one is an
--     incompatible choice;
--   * row-level security on carbon_coefficient only shows published datasets
--     to the API roles, in case the tables are ever exposed again.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- Licence fields
-- -----------------------------------------------------------------------------
ALTER TABLE data_source
    ADD COLUMN attribution text CHECK (attribution IS NULL OR btrim(attribution) <> '');

COMMENT ON COLUMN data_source.licence IS
    'The licence or terms of use under which the source publishes its data, in words, as reviewed in docs/licensing/source-register.md.';
COMMENT ON COLUMN data_source.redistribution IS
    'allowed: the registry compiles and serves the values. restricted: listed, but values not served. unknown: terms not yet established. Values from restricted and unknown sources are withheld by the API.';
COMMENT ON COLUMN data_source.attribution IS
    'Attribution text the licence requires to accompany the data. Returned with every dataset from this source.';

-- -----------------------------------------------------------------------------
-- The rule: why a value is withheld (NULL = published)
-- -----------------------------------------------------------------------------
CREATE FUNCTION api_internal.withheld_reason(p_redistribution text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE
SET search_path = ''
AS $$
    SELECT CASE p_redistribution
        WHEN 'allowed'    THEN NULL
        WHEN 'restricted' THEN 'The registry does not serve values from this source. See source_url to obtain it from the publisher.'
        ELSE                   'The source''s terms have not yet been established. See source_url to obtain it from the publisher.'
    END
$$;
REVOKE ALL ON FUNCTION api_internal.withheld_reason(text) FROM PUBLIC;
COMMENT ON FUNCTION api_internal.withheld_reason IS
    'Publication rule: NULL if values from a source with this redistribution status may be published, otherwise the reason they are withheld.';

-- -----------------------------------------------------------------------------
-- Selection engine, rule version 1.1: withheld values are not selectable
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION selection.rule_version() RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $$ SELECT '1.1' $$;

-- The compatibility checks, in the order they are reported.
CREATE FUNCTION selection.check_names() RETURNS text[]
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $$ SELECT ARRAY['status', 'indicator', 'modules', 'not_yet_valid', 'expired', 'geography', 'value_withheld'] $$;

-- Same as version 1.0 (20261217000300), plus the value_withheld check:
--   value_withheld  the source's terms allow its value to be published
CREATE OR REPLACE FUNCTION selection.candidates(
    p_material_id           text,
    p_location              text    DEFAULT 'AU',
    p_assessment_date       date    DEFAULT current_date,
    p_indicator             text    DEFAULT 'GWP-total',
    p_modules               text[]  DEFAULT ARRAY['A1', 'A2', 'A3'],
    p_allow_non_australian  boolean DEFAULT true
) RETURNS SETOF selection.candidate
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
DECLARE
    v_modules text[];
BEGIN
    v_modules := selection.check_request(p_material_id, p_location, p_assessment_date, p_indicator, p_modules);

    RETURN QUERY
    WITH RECURSIVE location_chain AS (
        -- the location and its ancestors, e.g. AU-VIC (0), AU (1)
        SELECT g.code, g.parent_code, 0 AS distance
        FROM public.geography g
        WHERE g.code = p_location
        UNION ALL
        SELECT g.code, g.parent_code, lc.distance + 1
        FROM public.geography g
        JOIN location_chain lc ON g.code = lc.parent_code
    ),
    applicable AS (
        SELECT lc.code, lc.distance FROM location_chain lc
        UNION ALL
        -- top-level non-Australian geographies (GLO, RoW), least specific
        SELECT g.code, (SELECT max(lc.distance) FROM location_chain lc) + 1
        FROM public.geography g
        WHERE p_allow_non_australian AND g.parent_code IS NULL AND NOT g.is_australian
    ),
    datasets AS (
        SELECT c.id, c.product_id, c.geography_code, c.status, c.gwp_indicator, c.gwp_value,
               g.is_australian, g.parent_code AS geography_parent,
               st.code AS source_type, st.priority_rank,
               ds.redistribution,
               d.publication_date, d.valid_from, d.valid_until,
               ARRAY(SELECT cm.module_code
                     FROM public.carbon_coefficient_module cm
                     JOIN public.lifecycle_module lm ON lm.code = cm.module_code
                     WHERE cm.coefficient_id = c.id
                     ORDER BY lm.sort_order) AS modules,
               a.distance
        FROM public.carbon_coefficient c
        JOIN public.source_document d ON d.id = c.source_document_id
        JOIN public.data_source ds    ON ds.id = d.data_source_id
        JOIN public.source_type st    ON st.code = ds.source_type
        JOIN public.geography g       ON g.code = c.geography_code
        LEFT JOIN applicable a        ON a.code = c.geography_code
        WHERE c.material_id = p_material_id
    ),
    checked AS (
        SELECT ds.*,
               array_remove(ARRAY[
                   CASE WHEN ds.status <> 'active'                THEN 'status' END,
                   CASE WHEN ds.gwp_indicator <> p_indicator      THEN 'indicator' END,
                   CASE WHEN ds.modules <> v_modules              THEN 'modules' END,
                   CASE WHEN ds.valid_from > p_assessment_date    THEN 'not_yet_valid' END,
                   CASE WHEN ds.valid_until < p_assessment_date   THEN 'expired' END,
                   CASE WHEN ds.distance IS NULL                  THEN 'geography' END,
                   CASE WHEN api_internal.withheld_reason(ds.redistribution) IS NOT NULL THEN 'value_withheld' END
               ], NULL) AS reasons
        FROM datasets ds
    ),
    ranked AS (
        SELECT ck.*,
               CASE WHEN cardinality(ck.reasons) = 0 THEN
                   row_number() OVER (
                       PARTITION BY cardinality(ck.reasons) = 0
                       ORDER BY ck.distance, ck.priority_rank, ck.gwp_value DESC,
                                ck.publication_date DESC NULLS LAST, ck.id)
               END AS rnk
        FROM checked ck
    )
    SELECT r.id,
           r.product_id,
           r.product_id IS NOT NULL,
           r.geography_code,
           CASE WHEN NOT r.is_australian THEN 'international'
                WHEN r.geography_parent IS NULL THEN 'national'
                ELSE 'state_or_territory' END,
           r.distance,
           r.source_type,
           r.priority_rank,
           r.gwp_value,
           r.publication_date,
           cardinality(r.reasons) = 0,
           r.reasons,
           r.rnk::integer,
           coalesce(r.rnk = 1, false)
    FROM ranked r
    ORDER BY r.rnk NULLS LAST, r.distance NULLS LAST, r.priority_rank, r.id;
END
$$;

-- Same as version 1.0, with the list of checks taken from selection.check_names().
CREATE OR REPLACE FUNCTION selection.select_coefficient(
    p_material_id           text,
    p_location              text    DEFAULT 'AU',
    p_assessment_date       date    DEFAULT current_date,
    p_indicator             text    DEFAULT 'GWP-total',
    p_modules               text[]  DEFAULT ARRAY['A1', 'A2', 'A3'],
    p_allow_non_australian  boolean DEFAULT true,
    p_product_id            text    DEFAULT NULL,
    p_coefficient_id        text    DEFAULT NULL,
    p_unit                  text    DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
DECLARE
    v_modules      text[];
    v_unit         text;
    v_factor       numeric;
    v_rows         selection.candidate[];
    v_mode         text;
    v_status       text;
    v_sel          selection.candidate;
    v_runner_up    selection.candidate;
    v_default      selection.candidate;
    v_failed       jsonb := '[]'::jsonb;
    v_decided_by   text;
    v_summary      text;
    v_reason       jsonb;
BEGIN
    v_modules := selection.check_request(p_material_id, p_location, p_assessment_date, p_indicator, p_modules,
                                         p_product_id, p_coefficient_id);
    SELECT functional_unit INTO v_unit FROM public.material WHERE id = p_material_id;
    v_factor := selection.unit_factor(v_unit, p_unit);

    SELECT array_agg(c) INTO v_rows
    FROM selection.candidates(p_material_id, p_location, p_assessment_date, p_indicator, v_modules,
                              p_allow_non_australian) c;
    v_rows := coalesce(v_rows, '{}');

    SELECT c.* INTO v_default FROM unnest(v_rows) c WHERE c.is_default_selection;
    v_mode := CASE WHEN p_product_id IS NULL AND p_coefficient_id IS NULL THEN 'default' ELSE 'designer_choice' END;

    IF v_mode = 'default' THEN
        v_sel := v_default;
        v_status := CASE WHEN v_sel.coefficient_id IS NULL THEN 'no_compatible_dataset' ELSE 'selected' END;
    ELSE
        SELECT c.* INTO v_sel
        FROM unnest(v_rows) c
        WHERE c.is_eligible
          AND (c.product_id = p_product_id OR c.coefficient_id = p_coefficient_id)
        ORDER BY c.rank
        LIMIT 1;
        IF v_sel.coefficient_id IS NULL THEN
            v_status := 'incompatible_choice';
            SELECT coalesce(jsonb_agg(jsonb_build_object('coefficient_id', c.coefficient_id,
                                                         'failed_checks', to_jsonb(c.exclusion_reasons))
                                      ORDER BY c.coefficient_id), '[]'::jsonb)
            INTO v_failed
            FROM unnest(v_rows) c
            WHERE c.product_id = p_product_id OR c.coefficient_id = p_coefficient_id;
        ELSE
            v_status := 'selected';
        END IF;
    END IF;

    -- Why: which ranking step separated the selection from the next dataset.
    IF v_status = 'selected' AND v_mode = 'default' THEN
        SELECT c.* INTO v_runner_up FROM unnest(v_rows) c WHERE c.rank = 2;
        v_decided_by := CASE
            WHEN v_runner_up.coefficient_id IS NULL                              THEN 'only_compatible_dataset'
            WHEN v_runner_up.geography_distance <> v_sel.geography_distance      THEN 'geography'
            WHEN v_runner_up.source_priority <> v_sel.source_priority            THEN 'source_priority'
            WHEN v_runner_up.gwp_value <> v_sel.gwp_value                        THEN 'highest_value'
            WHEN v_runner_up.publication_date IS DISTINCT FROM v_sel.publication_date THEN 'newest_publication'
            ELSE 'coefficient_id' END;
        v_summary := format('Selected the %s dataset for %s (%s): %s.',
            v_sel.source_type, v_sel.geography_code, replace(v_sel.geography_level, '_', ' '),
            CASE v_decided_by
                WHEN 'only_compatible_dataset' THEN 'it is the only compatible dataset'
                WHEN 'geography'          THEN 'it is the most geographically specific compatible dataset'
                WHEN 'source_priority'    THEN 'its source type has the highest priority among equally specific datasets'
                WHEN 'highest_value'      THEN 'it has the highest value among equally ranked datasets (the conservative default)'
                WHEN 'newest_publication' THEN 'it is the most recently published of equally ranked datasets'
                ELSE 'equally ranked datasets are ordered by id' END);
    ELSIF v_status = 'selected' THEN
        v_decided_by := 'designer_choice';
        v_summary := format('Used the designer''s choice: the %s dataset for %s (%s), which passes every compatibility check.%s',
            v_sel.source_type, v_sel.geography_code, replace(v_sel.geography_level, '_', ' '),
            CASE WHEN v_sel.is_default_selection THEN ' It is also the default selection.'
                 ELSE format(' The default selection would be %s.', v_default.coefficient_id) END);
    ELSIF v_status = 'incompatible_choice' THEN
        v_summary := CASE WHEN v_failed = '[]'::jsonb
            THEN 'The chosen product has no datasets in the registry. No other dataset was substituted.'
            ELSE 'The chosen ' || CASE WHEN p_product_id IS NOT NULL THEN 'product' ELSE 'dataset' END
                 || ' fails the compatibility checks listed in failed_checks. No other dataset was substituted.' END;
    ELSE
        v_summary := 'No dataset for this material passes every compatibility check. See excluded_by_reason.';
    END IF;

    v_reason := jsonb_build_object(
        'summary', v_summary,
        'decided_by', v_decided_by,
        'geography_level', v_sel.geography_level,
        'geography_code', v_sel.geography_code,
        'source_type', v_sel.source_type,
        'source_priority', v_sel.source_priority,
        'rank', v_sel.rank,
        'default_coefficient_id', v_default.coefficient_id,
        'checks', to_jsonb(selection.check_names()),
        'ranking', jsonb_build_array('geography', 'source_priority', 'highest_value', 'newest_publication', 'coefficient_id'));

    RETURN jsonb_build_object(
        'status', v_status,
        'selection_mode', v_mode,
        'rule_version', selection.rule_version(),
        'request', jsonb_build_object(
            'material_id', p_material_id,
            'location', p_location,
            'assessment_date', p_assessment_date,
            'indicator', p_indicator,
            'modules', to_jsonb(v_modules),
            'allow_non_australian', p_allow_non_australian,
            'product_id', p_product_id,
            'coefficient_id', p_coefficient_id,
            'unit', coalesce(p_unit, v_unit)),
        'coefficient_id', v_sel.coefficient_id,
        'unit', coalesce(p_unit, v_unit),
        'unit_conversion_factor', v_factor,
        'reason', v_reason,
        'compatible_alternatives',
            (SELECT count(*) FROM unnest(v_rows) c
             WHERE c.is_eligible AND c.coefficient_id IS DISTINCT FROM v_sel.coefficient_id),
        'product_specific_alternatives',
            (SELECT count(*) FROM unnest(v_rows) c
             WHERE c.is_eligible AND c.is_product_specific AND c.coefficient_id IS DISTINCT FROM v_sel.coefficient_id),
        'excluded_count', (SELECT count(*) FROM unnest(v_rows) c WHERE NOT c.is_eligible),
        'excluded_by_reason',
            (SELECT jsonb_object_agg(k, (SELECT count(*) FROM unnest(v_rows) c WHERE k = ANY (c.exclusion_reasons)))
             FROM unnest(selection.check_names()) k),
        'failed_checks', v_failed);
END
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA selection FROM PUBLIC;

-- -----------------------------------------------------------------------------
-- API: withhold values, show attribution
-- Same columns as before (20261217000400), plus attribution at the end.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW api_v1.datasets AS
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
       CASE WHEN w.reason IS NULL THEN c.gwp_value END          AS gwp_value,
       'kgCO2e/' || c.unit               AS gwp_unit,
       c.unit,
       -- value exactly as declared by the source
       CASE WHEN w.reason IS NULL THEN c.declared_value END     AS declared_value,
       c.declared_value_unit,
       c.declared_quantity,
       c.declared_unit,
       CASE WHEN w.reason IS NULL THEN c.normalisation_note END AS normalisation_note,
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
       CASE WHEN w.reason IS NULL THEN c.source_attributes END  AS source_attributes,
       d.source_attributes               AS document_attributes,
       -- licensing
       ds.licence,
       ds.redistribution,
       w.reason IS NOT NULL              AS value_withheld,
       w.reason                          AS withheld_reason,
       ds.attribution
FROM public.carbon_coefficient c
JOIN public.material          m  ON m.id = c.material_id
LEFT JOIN public.product      p  ON p.id = c.product_id
LEFT JOIN public.manufacturer mf ON mf.id = p.manufacturer_id
JOIN public.source_document   d  ON d.id = c.source_document_id
JOIN public.data_source       ds ON ds.id = d.data_source_id
JOIN public.source_type       st ON st.code = ds.source_type
JOIN public.geography         g  ON g.code = c.geography_code
CROSS JOIN LATERAL (SELECT api_internal.withheld_reason(ds.redistribution) AS reason) w
LEFT JOIN LATERAL (
    SELECT array_agg(cm.module_code ORDER BY lm.sort_order) AS modules
    FROM public.carbon_coefficient_module cm
    JOIN public.lifecycle_module lm ON lm.code = cm.module_code
    WHERE cm.coefficient_id = c.id
) mods ON true;

COMMENT ON VIEW api_v1.datasets IS
    'Every carbon dataset (all statuses), one flat row each, with value, scope and provenance. Values from sources not classified allowed are withheld (value_withheld).';

-- Product options carry the attribution too.
ALTER TYPE api_v1.product_option ADD ATTRIBUTE attribution text;

CREATE OR REPLACE FUNCTION api_v1.material_products(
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
           c.is_eligible, c.exclusion_reasons, c.rank, c.is_default_selection,
           d.attribution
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
-- Row-level security: if the tables were ever exposed to the API roles again,
-- only datasets from sources whose values may be published would be visible.
-- (The table owner, the migrations and the api_v1 views are not affected.)
-- -----------------------------------------------------------------------------
DROP POLICY "Public read access" ON carbon_coefficient;
CREATE POLICY "Public read access to publishable datasets" ON carbon_coefficient
    FOR SELECT
    USING (EXISTS (SELECT 1
                   FROM source_document d
                   JOIN data_source ds ON ds.id = d.data_source_id
                   WHERE d.id = carbon_coefficient.source_document_id
                     AND ds.redistribution = 'allowed'));

-- -----------------------------------------------------------------------------
-- Privileges: the replaced view keeps its grants; re-grant for safety.
-- -----------------------------------------------------------------------------
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon')
       AND EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
        GRANT SELECT ON api_v1.datasets TO anon, authenticated;
        GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA api_v1 TO anon, authenticated;
    END IF;
END
$$;
