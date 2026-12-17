-- Tests for the publication rules (stage 5): values from sources whose terms
-- are not classified allowed are withheld, never selected, and attribution is
-- passed on.
--
-- Run against a database built from supabase/migrations/*.sql and
-- supabase/seed.sql:
--
--   psql "<connection string>" -v ON_ERROR_STOP=1 -q -f tests/publication_tests.sql
--
-- In the sample data, pcf-example-steel is 'restricted' (coef-0010, steel
-- sheet) and pcf-example-insulation is 'unknown' (coef-0017, glasswool); all
-- other sample sources are 'allowed'. Changes made here are rolled back.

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

CREATE FUNCTION pg_temp.factor(material text, indicator text DEFAULT 'GWP-total', location text DEFAULT 'AU',
                               product_id text DEFAULT NULL, on_date date DEFAULT DATE '2026-12-31')
RETURNS jsonb AS $$
    SELECT api_v1.material_factor(material, location, on_date, indicator, product_id => product_id)
$$ LANGUAGE sql;

DO $tests$
BEGIN

-- ---------------------------------------------------------------------------
-- Withheld values: provenance shown, value hidden
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('restricted source: value withheld',
  $q$SELECT value_withheld FROM api_v1.datasets WHERE coefficient_id = 'coef-0010'$q$, 'true');
PERFORM pg_temp.expect_eq('restricted source: normalised and declared values, note and source attributes are null',
  $q$SELECT gwp_value IS NULL AND declared_value IS NULL AND normalisation_note IS NULL AND source_attributes IS NULL
     FROM api_v1.datasets WHERE coefficient_id = 'coef-0010'$q$, 'true');
PERFORM pg_temp.expect_eq('restricted source: provenance still shown',
  $q$SELECT source_identifier || ' / ' || source_record_id || ' / ' || dataset_version || ' / ' || declared_unit
     FROM api_v1.datasets WHERE coefficient_id = 'coef-0010'$q$, 'PCF-EXAMPLE-0001 / Section 4.2 / 2025 / t');
PERFORM pg_temp.expect_eq('restricted source: reason explains the terms',
  $q$SELECT withheld_reason LIKE 'The registry does not serve values from this source.%'
     FROM api_v1.datasets WHERE coefficient_id = 'coef-0010'$q$, 'true');
PERFORM pg_temp.expect_eq('unknown terms: value withheld with its own reason',
  $q$SELECT value_withheld AND gwp_value IS NULL AND withheld_reason LIKE '%have not yet been established%'
     FROM api_v1.datasets WHERE coefficient_id = 'coef-0017'$q$, 'true');
PERFORM pg_temp.expect_eq('allowed sources: value published, no reason',
  $q$SELECT count(*) FROM api_v1.datasets
     WHERE redistribution = 'allowed' AND (value_withheld OR gwp_value IS NULL OR withheld_reason IS NOT NULL)$q$, '0');
PERFORM pg_temp.expect_eq('the stored value is unchanged (only the API hides it)',
  $q$SELECT gwp_value::text FROM carbon_coefficient WHERE id = 'coef-0010'$q$, '2.98');
PERFORM pg_temp.expect_eq('datasets endpoint: withheld rows listed, without values',
  $q$SELECT count(*) || ' rows, ' || count(gwp_value) || ' values'
     FROM api_v1.material_datasets('steel-sheet-coated-painted')$q$, '1 rows, 0 values');
PERFORM pg_temp.expect_eq('products endpoint: withheld product listed, flagged and without value',
  $q$SELECT value_withheld::text || ' ' || coalesce(gwp_value::text, 'null') || ' ' || array_to_string(exclusion_reasons, ',')
     FROM api_v1.material_products('insulation-glasswool-batt-r2-5', indicator => 'GWP-GHG', assessment_date => DATE '2026-12-31')$q$,
  'true null value_withheld');

-- ---------------------------------------------------------------------------
-- The selection engine never selects a withheld value
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('selection: withheld dataset not selected (steel sheet, restricted)',
  $q$SELECT pg_temp.factor('steel-sheet-coated-painted', 'GWP-GHG') ->> 'status'$q$, 'no_compatible_dataset');
PERFORM pg_temp.expect_eq('selection: reported under value_withheld',
  $q$SELECT pg_temp.factor('steel-sheet-coated-painted', 'GWP-GHG') -> 'excluded_by_reason' ->> 'value_withheld'$q$, '1');
PERFORM pg_temp.expect_eq('selection: withheld dataset not selected (glasswool, unknown)',
  $q$SELECT pg_temp.factor('insulation-glasswool-batt-r2-5', 'GWP-GHG') ->> 'status'$q$, 'no_compatible_dataset');
PERFORM pg_temp.expect_eq('selection: a designer''s choice of a withheld product is incompatible',
  $q$SELECT (f ->> 'status') || ' ' || (f -> 'failed_checks' -> 0 ->> 'failed_checks')
     FROM pg_temp.factor('insulation-glasswool-batt-r2-5', 'GWP-GHG', product_id => 'prd-glasswool-r25') f$q$,
  'incompatible_choice ["value_withheld"]');
PERFORM pg_temp.expect_eq('selection: value_withheld is one of the reported checks',
  $q$SELECT pg_temp.factor('cement-general-purpose') -> 'reason' -> 'checks' ? 'value_withheld'$q$, 'true');
PERFORM pg_temp.expect_eq('selection: rule version 1.1',
  $q$SELECT pg_temp.factor('cement-general-purpose') ->> 'rule_version'$q$, '1.1');

-- Withholding a source moves the selection to the next publishable dataset.
UPDATE data_source SET redistribution = 'restricted' WHERE id = 'nabers';
PERFORM pg_temp.expect_eq('selection: with NABERS restricted, a NSW project has no compatible 32 MPa dataset',
  $q$SELECT pg_temp.factor('concrete-ready-mix-32mpa', location => 'AU-NSW') ->> 'status'$q$, 'no_compatible_dataset');
PERFORM pg_temp.expect_eq('selection: ... and aluminium falls back to the custom GLO factor',
  $q$SELECT pg_temp.factor('aluminium-extrusion') -> 'selected' ->> 'coefficient_id'$q$, 'coef-0012');
UPDATE data_source SET redistribution = 'allowed' WHERE id = 'nabers';

-- Clearing a source publishes its values and makes them selectable.
UPDATE data_source SET redistribution = 'allowed' WHERE id = 'pcf-example-insulation';
PERFORM pg_temp.expect_eq('selection: once the source is cleared, its value is published and selected',
  $q$SELECT (f -> 'selected' ->> 'coefficient_id') || ' ' || (f -> 'selected' ->> 'gwp_value')
     FROM pg_temp.factor('insulation-glasswool-batt-r2-5', 'GWP-GHG') f$q$, 'coef-0017 1.52');
UPDATE data_source SET redistribution = 'unknown' WHERE id = 'pcf-example-insulation';

-- ---------------------------------------------------------------------------
-- Attribution
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('attribution: on every dataset of a source that requires it',
  $q$SELECT count(*) FILTER (WHERE attribution IS NOT NULL) || ' of ' || count(*)
     FROM api_v1.datasets WHERE data_source_id = 'custom'$q$, '2 of 2');
PERFORM pg_temp.expect_eq('attribution: included in the selected dataset of /factor',
  $q$SELECT pg_temp.factor('cement-general-purpose', on_date => DATE '2029-01-01') -> 'selected' ->> 'attribution'$q$,
  'Carbon Aggregator custom fallback factors, CC BY 4.0');
PERFORM pg_temp.expect_eq('attribution: null where none is required',
  $q$SELECT jsonb_typeof(pg_temp.factor('cement-general-purpose') -> 'selected' -> 'attribution')$q$, 'null');
PERFORM pg_temp.expect_eq('attribution: included in product options',
  $q$SELECT count(*) FROM pg_attribute WHERE attrelid = 'api_v1.product_option'::regclass AND attname = 'attribution'$q$, '1');
PERFORM pg_temp.expect_fail('attribution: blank text rejected',
  $q$UPDATE data_source SET attribution = '  ' WHERE id = 'auslci'$q$, 'data_source_attribution_check');

-- ---------------------------------------------------------------------------
-- Row-level security: direct table readers see only publishable datasets
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('rls: carbon_coefficient policy limits reads to allowed sources',
  $q$SELECT policyname FROM pg_policies WHERE tablename = 'carbon_coefficient' AND cmd = 'SELECT'$q$,
  'Public read access to publishable datasets');

END $tests$;

-- A role with table access but no special rights (rolled back at the end).
CREATE ROLE publication_test_reader NOLOGIN;
GRANT USAGE ON SCHEMA public TO publication_test_reader;
GRANT SELECT ON carbon_coefficient, source_document, data_source TO publication_test_reader;
GRANT publication_test_reader TO CURRENT_USER;  -- needed to SET ROLE where we are not superuser (Supabase)
SET LOCAL ROLE publication_test_reader;
CREATE TEMP TABLE rls_seen AS SELECT id FROM carbon_coefficient;
RESET ROLE;
DO $$
BEGIN
    PERFORM pg_temp.expect_eq('rls: a direct reader of the table sees 22 of 24 datasets',
      $q$SELECT count(*) FROM rls_seen$q$, '22');
    PERFORM pg_temp.expect_eq('rls: ... and not the withheld ones',
      $q$SELECT count(*) FROM rls_seen WHERE id IN ('coef-0010', 'coef-0017')$q$, '0');
END $$;

\pset footer off
SELECT CASE WHEN passed THEN 'PASS' ELSE 'FAIL' END AS result, name, detail FROM test_result;

DO $$
DECLARE failed int; total int;
BEGIN
    SELECT count(*) FILTER (WHERE NOT passed), count(*) INTO failed, total FROM test_result;
    IF failed > 0 THEN
        RAISE EXCEPTION '% of % publication tests failed', failed, total;
    END IF;
    RAISE NOTICE 'All % publication tests passed', total;
END $$;

ROLLBACK;
