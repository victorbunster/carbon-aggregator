-- =============================================================================
-- Carbon Aggregator: selection engine (stage 3), rule version 1.0
--
-- Chooses the most appropriate carbon coefficient for a material and a
-- project context, and explains the choice. Rules: docs/selection-rules.md.
--
--   selection.candidates(...)          every dataset of a material, with its
--                                      eligibility, exclusion reasons and rank
--   selection.select_coefficient(...)  the selected dataset and the reason
--
-- Selection is a read-only calculation: it never changes or hides data.
-- Source priority is read from source_type.priority_rank, and geographic
-- applicability from the geography hierarchy, so both are data, not code.
--
-- The functions are internal. Clients use them through the api_v1 schema;
-- maintainers can call them directly from SQL.
-- =============================================================================

CREATE SCHEMA selection;
COMMENT ON SCHEMA selection IS 'Coefficient selection engine (internal; exposed through api_v1).';

-- Change this, and docs/selection-rules.md, whenever the rules change.
CREATE FUNCTION selection.rule_version() RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $$ SELECT '1.0' $$;

-- One row of selection.candidates().
CREATE TYPE selection.candidate AS (
    coefficient_id        text,
    product_id            text,
    is_product_specific   boolean,
    geography_code        text,
    geography_level       text,      -- 'state_or_territory', 'national' or 'international'
    geography_distance    integer,   -- 0 = the project location itself; larger = less specific; NULL = not applicable
    source_type           text,
    source_priority       smallint,
    gwp_value             numeric,
    publication_date      date,
    is_eligible           boolean,
    exclusion_reasons     text[],    -- empty when eligible
    rank                  integer,   -- 1 = default selection; NULL when not eligible
    is_default_selection  boolean
);

-- -----------------------------------------------------------------------------
-- Request parsing and validation
--
-- Errors use SQLSTATE 22023 (invalid parameter) or P0002 (not found), with
-- DETAIL 'parameter: <name>' naming the offending API parameter.
-- -----------------------------------------------------------------------------

-- Parses a module expression into a sorted array of module codes:
-- 'A1-A3' -> {A1,A2,A3}; 'A1,A2,A3' -> {A1,A2,A3}; 'A1-A3,D' -> {A1,A2,A3,D}.
CREATE FUNCTION selection.parse_modules(p_modules text) RETURNS text[]
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
DECLARE
    v_part   text;
    v_bounds text[];
    v_lo     smallint;
    v_hi     smallint;
    v_codes  text[] := '{}';
BEGIN
    IF p_modules IS NULL OR btrim(p_modules) = '' THEN
        RAISE EXCEPTION 'modules must not be empty'
            USING ERRCODE = '22023', DETAIL = 'parameter: modules',
                  HINT = 'Use a range such as A1-A3, a list such as A1,A2,A3, or both, e.g. A1-A3,D.';
    END IF;
    FOREACH v_part IN ARRAY string_to_array(replace(p_modules, ' ', ''), ',') LOOP
        v_bounds := string_to_array(v_part, '-');
        IF cardinality(v_bounds) NOT IN (1, 2) THEN
            RAISE EXCEPTION 'Invalid module expression: %', v_part
                USING ERRCODE = '22023', DETAIL = 'parameter: modules', HINT = 'Example: A1-A3,C1-C4,D';
        END IF;
        SELECT sort_order INTO v_lo FROM public.lifecycle_module WHERE code = v_bounds[1];
        SELECT sort_order INTO v_hi FROM public.lifecycle_module WHERE code = v_bounds[cardinality(v_bounds)];
        IF v_lo IS NULL OR v_hi IS NULL THEN
            RAISE EXCEPTION 'Unknown life-cycle module in "%"', v_part
                USING ERRCODE = '22023', DETAIL = 'parameter: modules',
                      HINT = 'Valid modules: A1-A5, B1-B7, C1-C4, D.';
        END IF;
        IF v_hi < v_lo THEN
            RAISE EXCEPTION 'Module range "%" is in the wrong order', v_part
                USING ERRCODE = '22023', DETAIL = 'parameter: modules';
        END IF;
        v_codes := v_codes || ARRAY(SELECT code FROM public.lifecycle_module WHERE sort_order BETWEEN v_lo AND v_hi);
    END LOOP;
    RETURN ARRAY(SELECT code FROM public.lifecycle_module WHERE code = ANY (v_codes) ORDER BY sort_order);
END
$$;

-- Factor to convert a value per functional unit into a value per requested
-- unit. Only conversions within one dimension are possible (kg to t). Mass,
-- volume and area cannot be converted without densities or thicknesses, which
-- the registry does not hold, so such requests are rejected.
CREATE FUNCTION selection.unit_factor(p_functional_unit text, p_unit text) RETURNS numeric
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
BEGIN
    IF p_unit IS NULL OR p_unit = p_functional_unit THEN
        RETURN 1;
    ELSIF p_functional_unit = 'kg' AND p_unit = 't' THEN
        RETURN 1000;
    ELSIF p_unit IN ('kg', 't', 'm3', 'm2') THEN
        RAISE EXCEPTION 'Cannot convert a value per % into a value per %', p_functional_unit, p_unit
            USING ERRCODE = '22023', DETAIL = 'parameter: unit',
                  HINT = 'Converting between mass, volume and area needs a density or thickness, which the registry does not hold. '
                         || 'Use the material''s functional unit' || CASE WHEN p_functional_unit = 'kg' THEN ' (kg) or t.' ELSE ' (' || p_functional_unit || ').' END;
    ELSE
        RAISE EXCEPTION 'Unknown unit: %', p_unit
            USING ERRCODE = '22023', DETAIL = 'parameter: unit', HINT = 'Valid units: kg, t, m3, m2.';
    END IF;
END
$$;

-- Validates a selection request and returns the normalised module list.
CREATE FUNCTION selection.check_request(
    p_material_id     text,
    p_location        text,
    p_assessment_date date,
    p_indicator       text,
    p_modules         text[],
    p_product_id      text DEFAULT NULL,
    p_coefficient_id  text DEFAULT NULL
) RETURNS text[]
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
DECLARE
    v_owner   text;
    v_modules text[];
BEGIN
    IF NOT EXISTS (SELECT 1 FROM public.material WHERE id = p_material_id) THEN
        RAISE EXCEPTION 'Unknown material: %', p_material_id
            USING ERRCODE = 'P0002', DETAIL = 'parameter: material_id';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.geography WHERE code = p_location AND is_australian) THEN
        RAISE EXCEPTION 'location must be AU or an Australian state or territory code, got: %', coalesce(p_location, 'null')
            USING ERRCODE = '22023', DETAIL = 'parameter: location',
                  HINT = 'Valid locations: AU, AU-ACT, AU-NSW, AU-NT, AU-QLD, AU-SA, AU-TAS, AU-VIC, AU-WA.';
    END IF;
    IF p_assessment_date IS NULL THEN
        RAISE EXCEPTION 'assessment_date must not be null'
            USING ERRCODE = '22023', DETAIL = 'parameter: assessment_date';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.gwp_indicator WHERE code = p_indicator) THEN
        RAISE EXCEPTION 'Unknown GWP indicator: %', coalesce(p_indicator, 'null')
            USING ERRCODE = '22023', DETAIL = 'parameter: indicator',
                  HINT = 'Valid indicators: ' || (SELECT string_agg(code, ', ' ORDER BY code) FROM public.gwp_indicator) || '.';
    END IF;
    IF cardinality(p_modules) IS DISTINCT FROM (SELECT count(*) FROM public.lifecycle_module WHERE code = ANY (p_modules))
       OR cardinality(p_modules) IS NULL OR cardinality(p_modules) = 0 THEN
        RAISE EXCEPTION 'modules must be a non-empty list of known life-cycle modules'
            USING ERRCODE = '22023', DETAIL = 'parameter: modules';
    END IF;
    v_modules := ARRAY(SELECT code FROM public.lifecycle_module WHERE code = ANY (p_modules) ORDER BY sort_order);

    IF p_product_id IS NOT NULL AND p_coefficient_id IS NOT NULL THEN
        RAISE EXCEPTION 'Give at most one of product_id and coefficient_id'
            USING ERRCODE = '22023', DETAIL = 'parameter: product_id';
    END IF;
    IF p_product_id IS NOT NULL THEN
        SELECT material_id INTO v_owner FROM public.product WHERE id = p_product_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Unknown product: %', p_product_id
                USING ERRCODE = 'P0002', DETAIL = 'parameter: product_id';
        ELSIF v_owner <> p_material_id THEN
            RAISE EXCEPTION 'Product % belongs to material %, not %', p_product_id, v_owner, p_material_id
                USING ERRCODE = '22023', DETAIL = 'parameter: product_id';
        END IF;
    END IF;
    IF p_coefficient_id IS NOT NULL THEN
        SELECT material_id INTO v_owner FROM public.carbon_coefficient WHERE id = p_coefficient_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Unknown dataset: %', p_coefficient_id
                USING ERRCODE = 'P0002', DETAIL = 'parameter: coefficient_id';
        ELSIF v_owner <> p_material_id THEN
            RAISE EXCEPTION 'Dataset % belongs to material %, not %', p_coefficient_id, v_owner, p_material_id
                USING ERRCODE = '22023', DETAIL = 'parameter: coefficient_id';
        END IF;
    END IF;
    RETURN v_modules;
END
$$;

-- -----------------------------------------------------------------------------
-- Candidates: every dataset of the material, checked and ranked
--
-- Compatibility checks (all must pass):
--   status         the dataset is active
--   indicator      the GWP indicator matches exactly (no conversion)
--   modules        it covers exactly the requested life-cycle modules
--   not_yet_valid  its document is valid from on or before the assessment date
--   expired        its document is valid until on or after the assessment date
--                  (documents without an expiry date count as valid)
--   geography      it applies to the location: the location itself or one of
--                  its ancestors in the geography hierarchy (AU-VIC, AU), or,
--                  if non-Australian data is allowed, a top-level
--                  non-Australian geography (GLO, RoW)
--
-- Ranking of eligible datasets:
--   1. geographic specificity (distance from the location)
--   2. source priority (source_type.priority_rank)
--   3. highest gwp_value (conservative when the product is not yet known)
--   4. most recent publication date
--   5. coefficient id (deterministic)
-- -----------------------------------------------------------------------------
CREATE FUNCTION selection.candidates(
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
                   CASE WHEN ds.distance IS NULL                  THEN 'geography' END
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

-- -----------------------------------------------------------------------------
-- Selection: the chosen dataset, with the reason
--
-- Default mode: the rank-1 candidate.
-- Designer's choice (product_id or coefficient_id): the chosen product's best
-- compatible dataset, or the chosen dataset, if it passes every check, even
-- when another dataset ranks higher. If it fails, the status is
-- incompatible_choice and nothing else is substituted.
--
-- Returns a JSON object: status, selection_mode, rule_version, request,
-- coefficient_id, unit, unit_conversion_factor, reason,
-- compatible_alternatives, product_specific_alternatives, excluded_count,
-- excluded_by_reason, failed_checks.
-- -----------------------------------------------------------------------------
CREATE FUNCTION selection.select_coefficient(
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
        'checks', jsonb_build_array('status', 'indicator', 'modules', 'not_yet_valid', 'expired', 'geography'),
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
             FROM unnest(ARRAY['status', 'indicator', 'modules', 'not_yet_valid', 'expired', 'geography']) k),
        'failed_checks', v_failed);
END
$$;

-- Internal: only the database owner and SECURITY DEFINER API functions call these.
REVOKE ALL ON SCHEMA selection FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA selection FROM PUBLIC;

COMMENT ON FUNCTION selection.candidates IS 'Every dataset of a material with its eligibility, exclusion reasons and rank for a project context.';
COMMENT ON FUNCTION selection.select_coefficient IS 'Selects a coefficient (default or designer''s choice) and explains why. Rules: docs/selection-rules.md.';
