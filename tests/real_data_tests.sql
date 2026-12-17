-- Tests for the real dataset in a production-like database.
--
-- Run against a database built from supabase/migrations/*.sql and
-- supabase/real_data.sql (never the sample seed):
--
--   psql "<connection string>" -v ON_ERROR_STOP=1 -q -f tests/real_data_tests.sql
--
-- General checks hold for any version of the real dataset. Spot checks use
-- values from the NABERS National Material Emission Factors Database v2026.3
-- ("Default (uncertainty adjusted)" column) and the AusLCI V48 carbon emission
-- factors; update them when those releases are superseded. Changes made here
-- are rolled back.

BEGIN;

CREATE TEMP TABLE test_result (name text, passed boolean, detail text) ON COMMIT DROP;

CREATE FUNCTION pg_temp.expect_eq(label text, query text, expected text) RETURNS void AS $$
DECLARE actual text;
BEGIN
    EXECUTE query INTO actual;
    INSERT INTO test_result VALUES (label, actual IS NOT DISTINCT FROM expected,
                                    'expected ' || coalesce(expected, 'NULL') || ', got ' || coalesce(actual, 'NULL'));
END $$ LANGUAGE plpgsql;

CREATE FUNCTION pg_temp.factor(material text, indicator text DEFAULT 'GWP-GHG', location text DEFAULT 'AU-NSW',
                               on_date date DEFAULT DATE '2026-12-31', unit text DEFAULT NULL)
RETURNS jsonb AS $$
    SELECT api_v1.material_factor(material, location, on_date, indicator, unit => unit)
$$ LANGUAGE sql;

DO $tests$
BEGIN

-- ---------------------------------------------------------------------------
-- General: real data only, every value published with its source terms

PERFORM pg_temp.expect_eq('no sample data in the production build',
  $q$SELECT count(*)::text FROM source_document WHERE url LIKE 'https://example.org/%'$q$, '0');
PERFORM pg_temp.expect_eq('the real dataset has values',
  $q$SELECT (count(*) > 0)::text FROM api_v1.datasets$q$, 'true');
PERFORM pg_temp.expect_eq('no value from a source not classified allowed is visible',
  $q$SELECT count(*)::text FROM api_v1.datasets WHERE NOT value_withheld AND redistribution <> 'allowed'$q$, '0');
PERFORM pg_temp.expect_eq('every published value carries its licence summary and attribution',
  $q$SELECT count(*)::text FROM api_v1.datasets WHERE NOT value_withheld AND (licence IS NULL OR attribution IS NULL)$q$, '0');
PERFORM pg_temp.expect_eq('no value is withheld: every real source is allowed',
  $q$SELECT count(*)::text FROM api_v1.datasets WHERE value_withheld$q$, '0');

-- ---------------------------------------------------------------------------
-- NABERS NMEF v2026.3 spot checks

PERFORM pg_temp.expect_eq('NABERS: 46 coefficients from v2026.3',
  $q$SELECT count(*)::text FROM api_v1.datasets WHERE data_source_id = 'nabers-nmef' AND dataset_version = '2026.3'$q$, '46');
PERFORM pg_temp.expect_eq('NABERS: concrete over 25 to 32 MPa is selected, 468 kgCO2e/m3',
  $q$SELECT (pg_temp.factor('concrete-in-situ-25-32mpa') -> 'selected' ->> 'gwp_value') || ' '
          || (pg_temp.factor('concrete-in-situ-25-32mpa') -> 'selected' ->> 'gwp_unit')$q$, '468 kgCO2e/m3');
PERFORM pg_temp.expect_eq('NABERS: the selected value carries the NABERS attribution',
  $q$SELECT pg_temp.factor('concrete-in-situ-25-32mpa') -> 'selected' ->> 'attribution'$q$,
  'Source: NABERS National Material Emission Factors Database (nabers.gov.au)');
PERFORM pg_temp.expect_eq('NABERS: reinforcing steel 3.65 kgCO2e/kg, or 3650 per tonne',
  $q$SELECT (pg_temp.factor('steel-reinforcing') -> 'selected' ->> 'gwp_value') || ' / '
          || (pg_temp.factor('steel-reinforcing', unit => 't') -> 'selected' ->> 'gwp_value')$q$, '3.65 / 3650');
PERFORM pg_temp.expect_eq('NABERS: softwood 349 kgCO2e/m3, declared as published',
  $q$SELECT declared_value::text || ' ' || declared_unit FROM api_v1.datasets WHERE material_id = 'timber-softwood'$q$, '349 m3');
PERFORM pg_temp.expect_eq('NABERS: values are GWP-GHG, so a GWP-total request excludes them (with the AusLCI GWP-GHG and GWP-fossil rows: 1 + 3 + 3)',
  $q$SELECT pg_temp.factor('concrete-in-situ-25-32mpa', 'GWP-total') -> 'excluded_by_reason' ->> 'indicator'$q$, '7');
PERFORM pg_temp.expect_eq('NABERS: not valid before its publication date (2026-10-09)',
  $q$SELECT pg_temp.factor('concrete-in-situ-25-32mpa', on_date => DATE '2026-10-08') -> 'excluded_by_reason' ->> 'not_yet_valid'$q$, '1');
PERFORM pg_temp.expect_eq('NABERS: national data applies in every state',
  $q$SELECT pg_temp.factor('glass', location => 'AU-WA') -> 'selected' ->> 'gwp_value'$q$, '2.38');

-- ---------------------------------------------------------------------------
-- AusLCI V48 spot checks

PERFORM pg_temp.expect_eq('AusLCI: 47 processes, three indicators each (43 from the construction spreadsheet)',
  $q$SELECT count(*)::text || ' / ' || count(DISTINCT source_record_name)::text || ' / '
          || count(*) FILTER (WHERE source_identifier = 'AUSLCI-CEF-CONSTRUCTION')::text
     FROM api_v1.datasets WHERE data_source_id = 'auslci' AND dataset_version = 'V48'$q$, '141 / 47 / 129');
PERFORM pg_temp.expect_eq('AusLCI: full-precision value from the spreadsheet (hot mix asphalt, 2% bitumen)',
  $q$SELECT gwp_value::text FROM api_v1.datasets
     WHERE source_record_name = 'Asphalt, hot mix, 2% virgin bitumen, at plant' AND gwp_indicator = 'GWP-GHG'$q$, '0.051');
PERFORM pg_temp.expect_eq('AusLCI: for GWP-GHG, NABERS outranks AusLCI on the same material',
  $q$SELECT pg_temp.factor('concrete-in-situ-25-32mpa') -> 'selected' ->> 'source_type'$q$, 'NABERS');
PERFORM pg_temp.expect_eq('AusLCI: for GWP-total, the highest AusLCI 32 MPa mix is selected (389)',
  $q$SELECT (pg_temp.factor('concrete-in-situ-25-32mpa', 'GWP-total') -> 'selected' ->> 'gwp_value') || ' '
          || (pg_temp.factor('concrete-in-situ-25-32mpa', 'GWP-total') -> 'selected' ->> 'source_record_name')$q$,
  '389 Concrete 32 MPa, at batching plant');
PERFORM pg_temp.expect_eq('AusLCI: general purpose cement resolves to the highest of three (imported clinker, 0.974)',
  $q$SELECT pg_temp.factor('cement-general-purpose') -> 'selected' ->> 'gwp_value'$q$, '0.974');
PERFORM pg_temp.expect_eq('AusLCI: GWP-total of hardwood poles includes stored biogenic carbon (-698)',
  $q$SELECT pg_temp.factor('timber-poles-hardwood', 'GWP-total') -> 'selected' ->> 'gwp_value'$q$, '-698');
PERFORM pg_temp.expect_eq('AusLCI: attribution returned',
  $q$SELECT pg_temp.factor('plasterboard-10mm', 'GWP-fossil') -> 'selected' ->> 'attribution'$q$,
  'Source: AusLCI, Australian Life Cycle Assessment Society (www.auslci.com.au)');

END
$tests$;

\pset footer off
SELECT CASE WHEN passed THEN 'PASS' ELSE 'FAIL' END AS result, name, detail FROM test_result;

DO $$
DECLARE failed int; total int;
BEGIN
    SELECT count(*) FILTER (WHERE NOT passed), count(*) INTO failed, total FROM test_result;
    IF failed > 0 THEN
        RAISE EXCEPTION '% of % real data tests failed', failed, total;
    END IF;
    RAISE NOTICE 'All % real data tests passed', total;
END $$;

ROLLBACK;
