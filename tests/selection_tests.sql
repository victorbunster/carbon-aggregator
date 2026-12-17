-- Tests for the selection engine (stage 3) and the api_v1 functions (stage 4).
--
-- Run against a database built from supabase/migrations/*.sql and
-- supabase/seed.sql:
--
--   psql "<connection string>" -v ON_ERROR_STOP=1 -q -f tests/selection_tests.sql
--
-- Each test prints PASS or FAIL; the script fails if any test fails. Every
-- request uses a fixed assessment date, so results do not change over time.
-- Extra datasets inserted for some cases are rolled back at the end.
--
-- HTTP behaviour (status codes, CORS, exposed schemas) is tested separately
-- against a running Supabase API by tests/api_tests.py, and the publication
-- rules (withheld values, attribution) by tests/publication_tests.sql.

BEGIN;

CREATE TEMP TABLE test_result (name text, passed boolean, detail text) ON COMMIT DROP;

CREATE FUNCTION pg_temp.expect_eq(label text, query text, expected text) RETURNS void AS $$
DECLARE actual text;
BEGIN
    EXECUTE query INTO actual;
    INSERT INTO test_result VALUES (label, actual IS NOT DISTINCT FROM expected,
                                    'expected ' || coalesce(expected, 'NULL') || ', got ' || coalesce(actual, 'NULL'));
END $$ LANGUAGE plpgsql;

CREATE FUNCTION pg_temp.expect_fail(label text, stmt text, expected_error text) RETURNS void AS $$
BEGIN
    BEGIN
        EXECUTE stmt;
        INSERT INTO test_result VALUES (label, false, 'statement was accepted');
    EXCEPTION WHEN others THEN
        INSERT INTO test_result VALUES (label, strpos(SQLERRM, expected_error) > 0,
            CASE WHEN strpos(SQLERRM, expected_error) > 0 THEN 'rejected: ' || expected_error
                 ELSE 'wrong error: ' || left(SQLERRM, 120) END);
    END;
END $$ LANGUAGE plpgsql;

-- Shorthand: the selection engine's result for a request on 2026-12-31.
CREATE FUNCTION pg_temp.sel(material text, location text DEFAULT 'AU', indicator text DEFAULT 'GWP-total',
                            modules text DEFAULT 'A1-A3', allow_non_australian boolean DEFAULT true,
                            product_id text DEFAULT NULL, coefficient_id text DEFAULT NULL,
                            on_date date DEFAULT DATE '2026-12-31', unit text DEFAULT NULL)
RETURNS jsonb AS $$
    SELECT selection.select_coefficient(material, location, on_date, indicator, selection.parse_modules(modules),
                                        allow_non_australian, product_id, coefficient_id, unit)
$$ LANGUAGE sql;

DO $tests$
BEGIN

-- ---------------------------------------------------------------------------
-- Module expressions
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('modules: a range expands', $q$SELECT selection.parse_modules('A1-A3')::text$q$, '{A1,A2,A3}');
PERFORM pg_temp.expect_eq('modules: a list equals the range', $q$SELECT selection.parse_modules('A3, A1,A2')::text$q$, '{A1,A2,A3}');
PERFORM pg_temp.expect_eq('modules: ranges and single modules combine', $q$SELECT selection.parse_modules('A1-A3,D')::text$q$, '{A1,A2,A3,D}');
PERFORM pg_temp.expect_fail('modules: unknown module rejected', $q$SELECT selection.parse_modules('A1-A9')$q$, 'Unknown life-cycle module');
PERFORM pg_temp.expect_fail('modules: reversed range rejected', $q$SELECT selection.parse_modules('A3-A1')$q$, 'wrong order');

-- ---------------------------------------------------------------------------
-- Compatibility checks
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('geography: state data applies only in that state (32 MPa, NSW project -> national NABERS)',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', 'AU-NSW') ->> 'coefficient_id'$q$, 'coef-0003');
PERFORM pg_temp.expect_eq('geography: three Victorian datasets excluded for a NSW project',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', 'AU-NSW') -> 'excluded_by_reason' ->> 'geography'$q$, '3');
PERFORM pg_temp.expect_eq('geography: a national (AU) location does not use state data',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', 'AU') ->> 'coefficient_id'$q$, 'coef-0003');
PERFORM pg_temp.expect_eq('expired: brick EPD used while valid (January 2026)',
  $q$SELECT pg_temp.sel('brick-clay-fired', 'AU-VIC', on_date => DATE '2026-01-01') ->> 'coefficient_id'$q$, 'coef-0013');
PERFORM pg_temp.expect_eq('expired: brick EPD excluded after expiry, NABERS selected (December 2026)',
  $q$SELECT pg_temp.sel('brick-clay-fired', 'AU-VIC') ->> 'coefficient_id'$q$, 'coef-0022');
PERFORM pg_temp.expect_eq('expired: reported in excluded_by_reason',
  $q$SELECT pg_temp.sel('brick-clay-fired', 'AU-VIC') -> 'excluded_by_reason' ->> 'expired'$q$, '1');
PERFORM pg_temp.expect_eq('not yet valid: an EPD published after the assessment date is excluded',
  $q$SELECT exclusion_reasons::text FROM selection.candidates('concrete-ready-mix-32mpa', 'AU-VIC', DATE '2026-01-01')
     WHERE coefficient_id = 'coef-0021'$q$, '{not_yet_valid}');
PERFORM pg_temp.expect_eq('indicator: no GWP-total data for concrete block -> no compatible dataset',
  $q$SELECT pg_temp.sel('block-concrete-masonry') ->> 'status'$q$, 'no_compatible_dataset');
PERFORM pg_temp.expect_eq('indicator: requesting GWP-GHG selects the AusLCI block',
  $q$SELECT pg_temp.sel('block-concrete-masonry', indicator => 'GWP-GHG') ->> 'coefficient_id'$q$, 'coef-0014');
PERFORM pg_temp.expect_eq('indicator: rebar GWP-total uses the EPD''s GWP-total record',
  $q$SELECT pg_temp.sel('steel-reinforcing-bar') ->> 'coefficient_id'$q$, 'coef-0007');
PERFORM pg_temp.expect_eq('indicator: rebar GWP-GHG uses the same EPD''s GWP-GHG record over AusLCI',
  $q$SELECT pg_temp.sel('steel-reinforcing-bar', indicator => 'GWP-GHG') ->> 'coefficient_id'$q$, 'coef-0024');
PERFORM pg_temp.expect_eq('indicator: EN 15804+A1 GWP is not treated as GWP-total (hot-rolled steel)',
  $q$SELECT pg_temp.sel('steel-hot-rolled-section') ->> 'status'$q$, 'no_compatible_dataset');
PERFORM pg_temp.expect_eq('modules: A1-A3 request ignores the end-of-life record',
  $q$SELECT pg_temp.sel('plasterboard-10mm') ->> 'coefficient_id'$q$, 'coef-0015');
PERFORM pg_temp.expect_eq('modules: C1-C4 request selects the end-of-life record',
  $q$SELECT pg_temp.sel('plasterboard-10mm', modules => 'C1-C4') ->> 'coefficient_id'$q$, 'coef-0023');
PERFORM pg_temp.expect_eq('modules: a partial match does not count (A1-A3,C1-C4)',
  $q$SELECT pg_temp.sel('plasterboard-10mm', modules => 'A1-A3,C1-C4') ->> 'status'$q$, 'no_compatible_dataset');

-- ---------------------------------------------------------------------------
-- Fallback to non-Australian data
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('fallback: Australian EPD preferred over custom RoW (cement)',
  $q$SELECT pg_temp.sel('cement-general-purpose') ->> 'coefficient_id'$q$, 'coef-0005');
PERFORM pg_temp.expect_eq('fallback: custom selected once nothing Australian is compatible (cement EPD expired, 2029)',
  $q$SELECT pg_temp.sel('cement-general-purpose', on_date => DATE '2029-01-01') ->> 'coefficient_id'$q$, 'coef-0006');
PERFORM pg_temp.expect_eq('fallback: none when non-Australian data is not allowed',
  $q$SELECT pg_temp.sel('cement-general-purpose', allow_non_australian => false, on_date => DATE '2029-01-01') ->> 'status'$q$,
  'no_compatible_dataset');
PERFORM pg_temp.expect_eq('fallback: Australian NABERS preferred over custom GLO (aluminium)',
  $q$SELECT pg_temp.sel('aluminium-extrusion') ->> 'coefficient_id'$q$, 'coef-0011');

-- ---------------------------------------------------------------------------
-- Ranking
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('ranking: highest of several product EPDs by default (339 over 305 and 241)',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', 'AU-VIC') ->> 'coefficient_id'$q$, 'coef-0001');
PERFORM pg_temp.expect_eq('ranking: highest value comes before newest publication',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', 'AU-VIC') -> 'reason' ->> 'decided_by'$q$, 'highest_value');
PERFORM pg_temp.expect_eq('ranking: full order for a Victorian project',
  $q$SELECT string_agg(coefficient_id, ' > ' ORDER BY rank)
     FROM selection.candidates('concrete-ready-mix-32mpa', 'AU-VIC', DATE '2026-12-31')$q$,
  'coef-0001 > coef-0021 > coef-0002 > coef-0003');
PERFORM pg_temp.expect_eq('ranking: source priority decides between equally specific datasets (rebar GWP-GHG)',
  $q$SELECT pg_temp.sel('steel-reinforcing-bar', indicator => 'GWP-GHG') -> 'reason' ->> 'decided_by'$q$, 'source_priority');
PERFORM pg_temp.expect_eq('ranking: geography decides AU over RoW (cement)',
  $q$SELECT pg_temp.sel('cement-general-purpose') -> 'reason' ->> 'decided_by'$q$, 'geography');
PERFORM pg_temp.expect_eq('ranking: source priority comes from source_type.priority_rank',
  $q$SELECT (SELECT priority_rank FROM source_type WHERE code = 'EPD')::text$q$, '1');

-- ---------------------------------------------------------------------------
-- Output
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('output: rule version', $q$SELECT pg_temp.sel('cement-general-purpose') ->> 'rule_version'$q$, '1.1');
PERFORM pg_temp.expect_eq('output: default mode', $q$SELECT pg_temp.sel('cement-general-purpose') ->> 'selection_mode'$q$, 'default');
PERFORM pg_temp.expect_eq('output: compatible alternatives counted (32 MPa, VIC)',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', 'AU-VIC') ->> 'compatible_alternatives'$q$, '3');
PERFORM pg_temp.expect_eq('output: product-specific alternatives counted (32 MPa, VIC)',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', 'AU-VIC') ->> 'product_specific_alternatives'$q$, '2');
PERFORM pg_temp.expect_eq('output: reason has a summary',
  $q$SELECT (pg_temp.sel('concrete-ready-mix-32mpa', 'AU-VIC') -> 'reason' ->> 'summary') LIKE 'Selected the EPD dataset for AU-VIC%'$q$, 'true');
PERFORM pg_temp.expect_eq('output: no coefficient when nothing is compatible',
  $q$SELECT pg_temp.sel('block-concrete-masonry') ->> 'coefficient_id'$q$, NULL);
PERFORM pg_temp.expect_eq('output: unit t converts kg values by 1,000',
  $q$SELECT pg_temp.sel('cement-general-purpose', unit => 't') ->> 'unit_conversion_factor'$q$, '1000');
PERFORM pg_temp.expect_fail('output: mass cannot be converted to volume',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', unit => 't')$q$, 'Cannot convert a value per m3 into a value per t');
PERFORM pg_temp.expect_fail('output: unknown unit rejected',
  $q$SELECT pg_temp.sel('cement-general-purpose', unit => 'lb')$q$, 'Unknown unit');

-- ---------------------------------------------------------------------------
-- Designer's choice
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('choice: a lower-carbon EPD chosen by product is honoured',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', 'AU-VIC', product_id => 'prd-readymix-n32-lc') ->> 'coefficient_id'$q$, 'coef-0002');
PERFORM pg_temp.expect_eq('choice: marked as designer_choice',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', 'AU-VIC', product_id => 'prd-readymix-n32-lc') ->> 'selection_mode'$q$, 'designer_choice');
PERFORM pg_temp.expect_eq('choice: reason names the default it replaced',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', 'AU-VIC', product_id => 'prd-readymix-n32-lc') -> 'reason' ->> 'default_coefficient_id'$q$, 'coef-0001');
PERFORM pg_temp.expect_eq('choice: a dataset chosen by id is honoured (custom GLO over NABERS)',
  $q$SELECT pg_temp.sel('aluminium-extrusion', coefficient_id => 'coef-0012') ->> 'coefficient_id'$q$, 'coef-0012');
PERFORM pg_temp.expect_eq('choice: an expired EPD is reported as incompatible_choice',
  $q$SELECT pg_temp.sel('brick-clay-fired', 'AU-VIC', product_id => 'prd-brick-std') ->> 'status'$q$, 'incompatible_choice');
PERFORM pg_temp.expect_eq('choice: the failed check is named',
  $q$SELECT pg_temp.sel('brick-clay-fired', 'AU-VIC', product_id => 'prd-brick-std') -> 'failed_checks' -> 0 ->> 'failed_checks'$q$, '["expired"]');
PERFORM pg_temp.expect_eq('choice: nothing is substituted for an incompatible choice',
  $q$SELECT pg_temp.sel('brick-clay-fired', 'AU-VIC', product_id => 'prd-brick-std') ->> 'coefficient_id'$q$, NULL);
PERFORM pg_temp.expect_eq('choice: a Victorian product is incompatible with a NSW project',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', 'AU-NSW', product_id => 'prd-readymix-n32-lc') -> 'failed_checks' -> 0 ->> 'failed_checks'$q$, '["geography"]');
PERFORM pg_temp.expect_fail('choice: a product of another material is rejected',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', product_id => 'prd-reo-d500n')$q$, 'belongs to material steel-reinforcing-bar');
PERFORM pg_temp.expect_fail('choice: a dataset of another material is rejected',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', coefficient_id => 'coef-0005')$q$, 'belongs to material cement-general-purpose');
PERFORM pg_temp.expect_fail('choice: product and dataset together are rejected',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', product_id => 'prd-readymix-n32-lc', coefficient_id => 'coef-0002')$q$, 'at most one');

-- ---------------------------------------------------------------------------
-- Request validation
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_fail('request: unknown material', $q$SELECT pg_temp.sel('no-such-material')$q$, 'Unknown material');
PERFORM pg_temp.expect_fail('request: location outside Australia', $q$SELECT pg_temp.sel('cement-general-purpose', 'GLO')$q$, 'location must be AU');
PERFORM pg_temp.expect_fail('request: unknown indicator', $q$SELECT pg_temp.sel('cement-general-purpose', indicator => 'GWP-x')$q$, 'Unknown GWP indicator');
PERFORM pg_temp.expect_fail('request: unknown product', $q$SELECT pg_temp.sel('cement-general-purpose', product_id => 'nope')$q$, 'Unknown product');

-- ---------------------------------------------------------------------------
-- API functions (api_v1)
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('api: search by text', $q$SELECT count(*) FROM api_v1.search_materials(q => 'steel')$q$, '3');
PERFORM pg_temp.expect_eq('api: search by partial name', $q$SELECT string_agg(id, ',') FROM api_v1.search_materials(q => 'glul')$q$, 'timber-glulam');
PERFORM pg_temp.expect_eq('api: category includes subcategories (metals)', $q$SELECT count(*) FROM api_v1.search_materials(category => 'metals')$q$, '4');
PERFORM pg_temp.expect_eq('api: filter by functional unit', $q$SELECT count(*) FROM api_v1.search_materials(functional_unit => 'm2')$q$, '2');
PERFORM pg_temp.expect_eq('api: no filters lists every material', $q$SELECT count(*) FROM api_v1.search_materials()$q$, '15');
PERFORM pg_temp.expect_eq('api: category path and counts',
  $q$SELECT category_path || ' / ' || dataset_count || ' / ' || product_dataset_count
     FROM api_v1.materials WHERE id = 'concrete-ready-mix-32mpa'$q$, 'Concrete > Ready-mix concrete / 4 / 3');
PERFORM pg_temp.expect_eq('api: all datasets of a material', $q$SELECT count(*) FROM api_v1.material_datasets('concrete-ready-mix-32mpa')$q$, '4');
PERFORM pg_temp.expect_eq('api: datasets, Australian only', $q$SELECT count(*) FROM api_v1.material_datasets('cement-general-purpose', australian_only => true)$q$, '1');
PERFORM pg_temp.expect_eq('api: datasets by source type', $q$SELECT count(*) FROM api_v1.material_datasets('steel-reinforcing-bar', source_type => 'EPD')$q$, '2');
PERFORM pg_temp.expect_eq('api: datasets by indicator', $q$SELECT count(*) FROM api_v1.material_datasets('steel-reinforcing-bar', indicator => 'GWP-GHG')$q$, '2');
PERFORM pg_temp.expect_eq('api: datasets valid on a date', $q$SELECT string_agg(coefficient_id, ',') FROM api_v1.material_datasets('brick-clay-fired', valid_on => DATE '2026-12-31')$q$, 'coef-0022');
PERFORM pg_temp.expect_eq('api: product-specific datasets only', $q$SELECT count(*) FROM api_v1.material_datasets('concrete-ready-mix-32mpa', product_specific_only => true)$q$, '3');
PERFORM pg_temp.expect_eq('api: datasets by geography', $q$SELECT count(*) FROM api_v1.material_datasets('concrete-ready-mix-32mpa', geography => 'AU-VIC')$q$, '3');
PERFORM pg_temp.expect_eq('api: product options with the default marked',
  $q$SELECT string_agg(coefficient_id || ':' || rank || CASE WHEN is_default_selection THEN '*' ELSE '' END, ',' ORDER BY rank)
     FROM api_v1.material_products('concrete-ready-mix-32mpa', 'AU-VIC', DATE '2026-12-31')$q$,
  'coef-0001:1*,coef-0021:2,coef-0002:3');
PERFORM pg_temp.expect_eq('api: product options outside their state are listed as incompatible',
  $q$SELECT count(*) FILTER (WHERE NOT is_compatible AND exclusion_reasons = '{geography}')
     FROM api_v1.material_products('concrete-ready-mix-32mpa', 'AU-NSW', DATE '2026-12-31')$q$, '3');
PERFORM pg_temp.expect_eq('api: factor includes the selected dataset',
  $q$SELECT api_v1.material_factor('concrete-ready-mix-32mpa', 'AU-VIC', DATE '2026-12-31') -> 'selected' ->> 'product_name'$q$, 'N32 standard mix');
PERFORM pg_temp.expect_eq('api: factor value converted to the requested unit',
  $q$SELECT (api_v1.material_factor('cement-general-purpose', 'AU', DATE '2026-12-31', unit => 't') -> 'selected' ->> 'gwp_value')
         || ' ' || (api_v1.material_factor('cement-general-purpose', 'AU', DATE '2026-12-31', unit => 't') -> 'selected' ->> 'gwp_unit')$q$,
  '862 kgCO2e/t');
PERFORM pg_temp.expect_eq('api: declared value is not converted',
  $q$SELECT api_v1.material_factor('cement-general-purpose', 'AU', DATE '2026-12-31', unit => 't') -> 'selected' ->> 'declared_value'$q$, '862');
PERFORM pg_temp.expect_eq('api: selected is null when nothing is compatible',
  $q$SELECT jsonb_typeof(api_v1.material_factor('block-concrete-masonry', 'AU', DATE '2026-12-31') -> 'selected')$q$, 'null');
PERFORM pg_temp.expect_eq('api: modules accepted as a list',
  $q$SELECT api_v1.material_factor('plasterboard-10mm', 'AU', DATE '2026-12-31', modules => 'C1,C2,C3,C4') -> 'selected' ->> 'coefficient_id'$q$, 'coef-0023');
PERFORM pg_temp.expect_eq('api: values withheld only for the two example sources not classified allowed',
  $q$SELECT string_agg(coefficient_id, ',' ORDER BY coefficient_id) FROM api_v1.datasets WHERE value_withheld$q$,
  'coef-0010,coef-0017');
PERFORM pg_temp.expect_eq('api: product options use the dataset field names',
  $q$SELECT string_agg(a.attname, ',' ORDER BY a.attname) FROM pg_attribute a
     WHERE a.attrelid = 'api_v1.product_option'::regclass AND a.attnum > 0
       AND a.attname NOT IN (SELECT attname FROM pg_attribute WHERE attrelid = 'api_v1.datasets'::regclass)$q$,
  'exclusion_reasons,is_compatible,is_default_selection,rank');
PERFORM pg_temp.expect_fail('api: unknown material -> 404',
  $q$SELECT api_v1.material_factor('no-such-material')$q$, '"code" : "not_found"');
PERFORM pg_temp.expect_fail('api: unknown material in datasets -> 404',
  $q$SELECT * FROM api_v1.material_datasets('no-such-material')$q$, '"code" : "not_found"');
PERFORM pg_temp.expect_fail('api: unknown dataset id -> 404',
  $q$SELECT api_v1.material_factor('cement-general-purpose', coefficient_id => 'coef-9999')$q$, '"code" : "not_found"');
PERFORM pg_temp.expect_fail('api: invalid parameter -> 400 naming the parameter',
  $q$SELECT api_v1.material_factor('concrete-ready-mix-32mpa', unit => 't')$q$, '"details" : "parameter: unit"');
PERFORM pg_temp.expect_fail('api: unknown category -> 400',
  $q$SELECT * FROM api_v1.search_materials(category => 'no-such-category')$q$, '"code" : "invalid_parameter"');
PERFORM pg_temp.expect_fail('api: unknown source type -> 400',
  $q$SELECT * FROM api_v1.material_datasets('cement-general-purpose', source_type => 'ECOINVENT')$q$, 'Unknown source type');

-- ---------------------------------------------------------------------------
-- Cases built with extra datasets (rolled back at the end)
-- ---------------------------------------------------------------------------

-- A state dataset from a lower-priority source beats a national EPD.
INSERT INTO carbon_coefficient (id, material_id, source_document_id, source_record_id, geography_code, gwp_indicator,
    characterisation_method, system_boundary, data_specificity, declared_value, declared_quantity, declared_unit, gwp_value, unit)
VALUES ('test-nsw-plasterboard', 'plasterboard-10mm', 'doc-auslci-1-42', 'test-0001', 'AU-NSW', 'GWP-total',
        'EF 3.1', 'cradle-to-gate', 'industry-average', 1.9, 1, 'm2', 1.9, 'm2');
INSERT INTO carbon_coefficient_module VALUES ('test-nsw-plasterboard', 'A1'), ('test-nsw-plasterboard', 'A2'), ('test-nsw-plasterboard', 'A3');
PERFORM pg_temp.expect_eq('extra: a NSW AusLCI dataset beats the national EPD for a NSW project',
  $q$SELECT pg_temp.sel('plasterboard-10mm', 'AU-NSW') ->> 'coefficient_id'$q$, 'test-nsw-plasterboard');
PERFORM pg_temp.expect_eq('extra: ... decided by geography',
  $q$SELECT pg_temp.sel('plasterboard-10mm', 'AU-NSW') -> 'reason' ->> 'decided_by'$q$, 'geography');
PERFORM pg_temp.expect_eq('extra: ... but not for a Victorian project',
  $q$SELECT pg_temp.sel('plasterboard-10mm', 'AU-VIC') ->> 'coefficient_id'$q$, 'coef-0015');

-- Equal on everything except publication date: the newest wins.
INSERT INTO source_document (id, data_source_id, external_id, title, version, publication_date, valid_from)
VALUES ('test-doc-nabers-2026', 'nabers', 'NABERS-EE-MATERIALS-EXAMPLE', 'NABERS test release', '2026.1', '2026-07-01', '2026-07-01');
INSERT INTO carbon_coefficient (id, material_id, source_document_id, source_record_id, geography_code, gwp_indicator,
    characterisation_method, system_boundary, data_specificity, declared_value, declared_quantity, declared_unit, gwp_value, unit)
VALUES ('test-aluminium-2026', 'aluminium-extrusion', 'test-doc-nabers-2026', 'NABERS-EX-0031', 'AU', 'GWP-total',
        'EF 3.1', 'cradle-to-gate', 'industry-average', 14.8, 1, 'kg', 14.8, 'kg');
INSERT INTO carbon_coefficient_module VALUES ('test-aluminium-2026', 'A1'), ('test-aluminium-2026', 'A2'), ('test-aluminium-2026', 'A3');
PERFORM pg_temp.expect_eq('extra: newest publication wins when everything else is equal',
  $q$SELECT pg_temp.sel('aluminium-extrusion') ->> 'coefficient_id'$q$, 'test-aluminium-2026');
PERFORM pg_temp.expect_eq('extra: ... decided by newest_publication',
  $q$SELECT pg_temp.sel('aluminium-extrusion') -> 'reason' ->> 'decided_by'$q$, 'newest_publication');

-- Equal on everything: the coefficient id decides, so the result is stable.
INSERT INTO carbon_coefficient (id, material_id, source_document_id, source_record_id, geography_code, gwp_indicator,
    characterisation_method, system_boundary, data_specificity, declared_value, declared_quantity, declared_unit, gwp_value, unit)
VALUES ('coef-zz-tie', 'glass-float-clear', 'doc-nabers-2025', 'test-tie', 'AU', 'GWP-total',
        'EF 3.1', 'cradle-to-gate', 'industry-average', 1.36, 1, 'kg', 1.36, 'kg');
INSERT INTO carbon_coefficient_module VALUES ('coef-zz-tie', 'A1'), ('coef-zz-tie', 'A2'), ('coef-zz-tie', 'A3');
PERFORM pg_temp.expect_eq('extra: a full tie is resolved by coefficient id',
  $q$SELECT pg_temp.sel('glass-float-clear') ->> 'coefficient_id'$q$, 'coef-0016');
PERFORM pg_temp.expect_eq('extra: ... decided by coefficient_id',
  $q$SELECT pg_temp.sel('glass-float-clear') -> 'reason' ->> 'decided_by'$q$, 'coefficient_id');

-- A superseded dataset is never selected.
UPDATE carbon_coefficient SET status = 'superseded' WHERE id = 'coef-0001';
PERFORM pg_temp.expect_eq('extra: a superseded dataset is excluded and the next one selected',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', 'AU-VIC') ->> 'coefficient_id'$q$, 'coef-0021');
PERFORM pg_temp.expect_eq('extra: ... reported under status',
  $q$SELECT pg_temp.sel('concrete-ready-mix-32mpa', 'AU-VIC') -> 'excluded_by_reason' ->> 'status'$q$, '1');

-- The source priority order is data: changing it changes the result.
UPDATE source_type SET priority_rank = priority_rank + 10;
UPDATE source_type SET priority_rank = CASE code WHEN 'AUSLCI' THEN 1 WHEN 'EPD' THEN 2 ELSE priority_rank END;
PERFORM pg_temp.expect_eq('extra: reordering source_type.priority_rank changes the selection (AusLCI first)',
  $q$SELECT pg_temp.sel('steel-reinforcing-bar', indicator => 'GWP-GHG') ->> 'coefficient_id'$q$, 'coef-0008');

END $tests$;

\pset footer off
SELECT CASE WHEN passed THEN 'PASS' ELSE 'FAIL' END AS result, name, detail FROM test_result;

DO $$
DECLARE failed int; total int;
BEGIN
    SELECT count(*) FILTER (WHERE NOT passed), count(*) INTO failed, total FROM test_result;
    IF failed > 0 THEN
        RAISE EXCEPTION '% of % selection and API tests failed', failed, total;
    END IF;
    RAISE NOTICE 'All % selection and API tests passed', total;
END $$;

ROLLBACK;
