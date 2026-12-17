-- Database tests for the Supabase migrations and seed.
--
-- Run against a database built from supabase/migrations/*.sql and
-- supabase/seed.sql (for example after `supabase db reset`):
--
--   psql "<connection string>" -v ON_ERROR_STOP=1 -q -f tests/db_tests.sql
--
-- Each test prints PASS or FAIL. The script raises an error (non-zero exit with
-- ON_ERROR_STOP) if any test fails. Everything runs inside a transaction that
-- is rolled back, so the database is left unchanged.

BEGIN;

CREATE TEMP TABLE test_result (name text, passed boolean, detail text) ON COMMIT DROP;

-- A statement that must be rejected, by the named constraint (or with an
-- error message containing the given text).
CREATE FUNCTION pg_temp.expect_fail(label text, stmt text, expected_error text) RETURNS void AS $$
BEGIN
    BEGIN
        EXECUTE stmt;
        INSERT INTO test_result VALUES (label, false, 'statement was accepted');
    EXCEPTION WHEN others THEN
        INSERT INTO test_result VALUES (label, strpos(SQLERRM, expected_error) > 0,
            CASE WHEN strpos(SQLERRM, expected_error) > 0 THEN 'rejected by ' || expected_error
                 ELSE 'wrong error: ' || left(SQLERRM, 100) END);
    END;
END $$ LANGUAGE plpgsql;

-- A query that must return the expected single value.
CREATE FUNCTION pg_temp.expect_eq(label text, query text, expected text) RETURNS void AS $$
DECLARE actual text;
BEGIN
    EXECUTE query INTO actual;
    INSERT INTO test_result VALUES (label, actual IS NOT DISTINCT FROM expected,
                                    'expected ' || coalesce(expected, 'NULL') || ', got ' || coalesce(actual, 'NULL'));
END $$ LANGUAGE plpgsql;

DO $tests$
BEGIN

-- ---------------------------------------------------------------------------
-- Seed imported as expected
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('24 coefficients imported', 'SELECT count(*) FROM carbon_coefficient', '24');
PERFORM pg_temp.expect_eq('15 materials imported', 'SELECT count(*) FROM material', '15');
PERFORM pg_temp.expect_eq('14 source documents imported', 'SELECT count(*) FROM source_document', '14');
PERFORM pg_temp.expect_eq('73 module rows imported (23 x A1-A3, 1 x C1-C4)', 'SELECT count(*) FROM carbon_coefficient_module', '73');
PERFORM pg_temp.expect_eq('view returns one row per coefficient', 'SELECT count(*) FROM v_coefficient', '24');
PERFORM pg_temp.expect_eq('several datasets for one material (32 MPa concrete)',
  $q$SELECT count(*) FROM carbon_coefficient WHERE material_id = 'concrete-ready-mix-32mpa'$q$, '4');
PERFORM pg_temp.expect_eq('original declared value kept (rebar: 1.24 tCO2e per t)',
  $q$SELECT declared_value || ' ' || declared_value_unit || ' per ' || declared_quantity || ' ' || declared_unit
     FROM carbon_coefficient WHERE id = 'coef-0007'$q$, '1.24 tCO2e per 1 t');
PERFORM pg_temp.expect_eq('source attributes kept (EPD production route)',
  $q$SELECT source_attributes ->> 'production_route' FROM source_document WHERE id = 'doc-epd-0004'$q$, 'EAF');
PERFORM pg_temp.expect_eq('Australian geographies: AU plus 8 states and territories',
  'SELECT count(*) FROM geography WHERE is_australian', '9');
PERFORM pg_temp.expect_eq('22 of 24 datasets apply in Australia',
  'SELECT count(*) FROM v_coefficient WHERE is_australian', '22');
PERFORM pg_temp.expect_eq('five source types in priority order',
  $q$SELECT string_agg(code, ' > ' ORDER BY priority_rank) FROM source_type$q$,
  'EPD > PCF > NABERS > AUSLCI > CUSTOM');
PERFORM pg_temp.expect_eq('brick EPD reported as expired',
  $q$SELECT string_agg(coefficient_id, ',') FROM v_coefficient WHERE valid_until < DATE '2026-12-01'$q$,
  'coef-0013');

-- ---------------------------------------------------------------------------
-- Access control (Supabase API)
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('row-level security on every table',
  $q$SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = 'public' AND c.relkind = 'r' AND NOT c.relrowsecurity$q$, '0');
PERFORM pg_temp.expect_eq('every table has a public read policy',
  $q$SELECT count(*) FROM pg_tables t WHERE t.schemaname = 'public'
     AND NOT EXISTS (SELECT 1 FROM pg_policies p WHERE p.schemaname = 'public' AND p.tablename = t.tablename
                     AND p.cmd = 'SELECT')$q$, '0');
PERFORM pg_temp.expect_eq('no policy allows writes',
  $q$SELECT count(*) FROM pg_policies WHERE schemaname = 'public' AND cmd <> 'SELECT'$q$, '0');
PERFORM pg_temp.expect_eq('view runs with the caller''s permissions',
  $q$SELECT 'security_invoker=true' = ANY (reloptions) FROM pg_class WHERE relname = 'v_coefficient'$q$, 'true');

-- ---------------------------------------------------------------------------
-- updated_at is maintained
-- ---------------------------------------------------------------------------
UPDATE material SET description = description WHERE id = 'timber-glulam';
PERFORM pg_temp.expect_eq('updated_at set on update',
  $q$SELECT updated_at = now() AND updated_at > created_at FROM material WHERE id = 'timber-glulam'$q$, 'true');

-- ---------------------------------------------------------------------------
-- Duplicates are rejected
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_fail('same source record imported twice',
  $q$INSERT INTO carbon_coefficient (id, material_id, source_document_id, source_record_id, geography_code,
     gwp_indicator, characterisation_method, system_boundary, data_specificity, declared_value,
     declared_quantity, declared_unit, gwp_value, unit)
     SELECT 'dup-1', material_id, source_document_id, source_record_id, geography_code, gwp_indicator,
            characterisation_method, system_boundary, data_specificity, declared_value, declared_quantity,
            declared_unit, gwp_value, unit
     FROM carbon_coefficient WHERE id = 'coef-0001'$q$,
  'uq_coefficient_source_record');
PERFORM pg_temp.expect_fail('material name differing only in case',
  $q$INSERT INTO material (id, name, category_id, functional_unit)
     VALUES ('rebar-copy', 'STEEL REINFORCING BAR', 'metals.steel', 'kg')$q$,
  'ux_material_name');
PERFORM pg_temp.expect_fail('duplicate document version',
  $q$INSERT INTO source_document (id, data_source_id, external_id, title, version)
     VALUES ('dup', 'epd-australasia', 'EPD-EXAMPLE-0004', 'dup', '1.0')$q$,
  'source_document_data_source_id_external_id_version_key');
PERFORM pg_temp.expect_fail('two sibling categories with the same name',
  $q$INSERT INTO material_category (id, parent_id, name) VALUES ('metals.steel2', 'metals', 'Steel')$q$,
  'material_category_parent_id_name_key');
PERFORM pg_temp.expect_fail('duplicate source priority rank',
  $q$INSERT INTO source_type VALUES ('OTHER', 'Other', 1, NULL)$q$,
  'source_type_priority_rank_key');

-- ---------------------------------------------------------------------------
-- Invalid data is rejected
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_fail('coefficient without a source record id',
  $q$INSERT INTO carbon_coefficient (id, material_id, source_document_id, geography_code, gwp_indicator,
     characterisation_method, system_boundary, data_specificity, declared_value, declared_quantity, declared_unit,
     gwp_value, unit) VALUES ('x0', 'steel-reinforcing-bar', 'doc-epd-0004', 'AU', 'GWP-total', 'm',
     'cradle-to-gate', 'product', 1, 1, 'kg', 1, 'kg')$q$,
  'null value in column "source_record_id"');
PERFORM pg_temp.expect_fail('unit differs from material functional unit',
  $q$INSERT INTO carbon_coefficient (id, material_id, source_document_id, source_record_id, geography_code,
     gwp_indicator, characterisation_method, system_boundary, data_specificity, declared_value,
     declared_quantity, declared_unit, gwp_value, unit) VALUES ('x1', 'steel-reinforcing-bar', 'doc-epd-0004',
     'r1', 'AU', 'GWP-total', 'm', 'cradle-to-gate', 'product', 1240, 1, 'm3', 1240, 'm3')$q$,
  'carbon_coefficient_material_id_unit_fkey');
PERFORM pg_temp.expect_fail('product belongs to a different material',
  $q$INSERT INTO carbon_coefficient (id, material_id, product_id, source_document_id, source_record_id,
     geography_code, gwp_indicator, characterisation_method, system_boundary, data_specificity, declared_value,
     declared_quantity, declared_unit, gwp_value, unit) VALUES ('x2', 'cement-general-purpose', 'prd-reo-d500n',
     'doc-epd-0004', 'r2', 'AU', 'GWP-total', 'm', 'cradle-to-gate', 'product', 1, 1, 'kg', 1, 'kg')$q$,
  'carbon_coefficient_product_id_material_id_fkey');
PERFORM pg_temp.expect_fail('normalised value inconsistent with declared value',
  $q$INSERT INTO carbon_coefficient (id, material_id, source_document_id, source_record_id, geography_code,
     gwp_indicator, characterisation_method, system_boundary, data_specificity, declared_value,
     declared_value_unit, declared_quantity, declared_unit, gwp_value, unit, normalisation_factor)
     VALUES ('x3', 'steel-reinforcing-bar', 'doc-epd-0004', 'r3', 'AU', 'GWP-total', 'm', 'cradle-to-gate',
     'product', 1.24, 'tCO2e', 1, 't', 1240, 'kg', 0.001)$q$,
  'ck_coefficient_normalisation');
PERFORM pg_temp.expect_fail('unknown geography',
  $q$INSERT INTO carbon_coefficient (id, material_id, source_document_id, source_record_id, geography_code,
     gwp_indicator, characterisation_method, system_boundary, data_specificity, declared_value,
     declared_quantity, declared_unit, gwp_value, unit) VALUES ('x4', 'steel-reinforcing-bar', 'doc-epd-0004',
     'r4', 'XX', 'GWP-total', 'm', 'cradle-to-gate', 'product', 1, 1, 'kg', 1, 'kg')$q$,
  'carbon_coefficient_geography_code_fkey');
PERFORM pg_temp.expect_fail('unknown GWP indicator',
  $q$INSERT INTO carbon_coefficient (id, material_id, source_document_id, source_record_id, geography_code,
     gwp_indicator, characterisation_method, system_boundary, data_specificity, declared_value,
     declared_quantity, declared_unit, gwp_value, unit) VALUES ('x5', 'steel-reinforcing-bar', 'doc-epd-0004',
     'r5', 'AU', 'GWP-made-up', 'm', 'cradle-to-gate', 'product', 1, 1, 'kg', 1, 'kg')$q$,
  'carbon_coefficient_gwp_indicator_fkey');
PERFORM pg_temp.expect_fail('zero declared quantity',
  $q$INSERT INTO carbon_coefficient (id, material_id, source_document_id, source_record_id, geography_code,
     gwp_indicator, characterisation_method, system_boundary, data_specificity, declared_value,
     declared_quantity, declared_unit, gwp_value, unit) VALUES ('x6', 'steel-reinforcing-bar', 'doc-epd-0004',
     'r6', 'AU', 'GWP-total', 'm', 'cradle-to-gate', 'product', 1, 0, 'kg', 1, 'kg')$q$,
  'carbon_coefficient_declared_quantity_check');
PERFORM pg_temp.expect_fail('invalid data_specificity',
  $q$INSERT INTO carbon_coefficient (id, material_id, source_document_id, source_record_id, geography_code,
     gwp_indicator, characterisation_method, system_boundary, data_specificity, declared_value,
     declared_quantity, declared_unit, gwp_value, unit) VALUES ('x7', 'steel-reinforcing-bar', 'doc-epd-0004',
     'r7', 'AU', 'GWP-total', 'm', 'cradle-to-gate', 'excellent', 1, 1, 'kg', 1, 'kg')$q$,
  'carbon_coefficient_data_specificity_check');
PERFORM pg_temp.expect_fail('unknown life-cycle module',
  $q$INSERT INTO carbon_coefficient_module VALUES ('coef-0007', 'A9')$q$,
  'carbon_coefficient_module_module_code_fkey');
PERFORM pg_temp.expect_fail('validity ends before it starts',
  $q$INSERT INTO source_document (id, data_source_id, external_id, title, version, valid_from, valid_until)
     VALUES ('bad', 'epd-australasia', 'EPD-X', 'x', '1', '2025-01-01', '2024-01-01')$q$,
  'ck_source_document_validity');
PERFORM pg_temp.expect_fail('source URL that is not http(s)',
  $q$INSERT INTO source_document (id, data_source_id, external_id, title, version, url)
     VALUES ('bad-url', 'epd-australasia', 'EPD-Y', 'y', '1', 'ftp://example.org/epd.pdf')$q$,
  'source_document_url_check');
PERFORM pg_temp.expect_fail('invalid redistribution value',
  $q$INSERT INTO data_source (id, source_type, name, publisher, redistribution)
     VALUES ('bad', 'EPD', 'x', 'x', 'maybe')$q$,
  'data_source_redistribution_check');
PERFORM pg_temp.expect_fail('unsupported normalised unit',
  $q$INSERT INTO material (id, name, category_id, functional_unit) VALUES ('pipe', 'Pipe', 'metals', 'm')$q$,
  'material_functional_unit_check');
PERFORM pg_temp.expect_fail('material id that is not a slug',
  $q$INSERT INTO material (id, name, category_id, functional_unit) VALUES ('Steel Pipe', 'Steel pipe', 'metals', 'kg')$q$,
  'material_id_check');
PERFORM pg_temp.expect_fail('ABN that is not 11 digits',
  $q$INSERT INTO manufacturer (id, name, abn) VALUES ('m-bad', 'Bad ABN Pty Ltd', '1234')$q$,
  'manufacturer_abn_check');
PERFORM pg_temp.expect_fail('Australian flag inconsistent with geography code',
  $q$INSERT INTO geography (code, name, parent_code, is_australian) VALUES ('AU-ZZ', 'Nowhere', 'AU', false)$q$,
  'ck_geography_is_australian');

END $tests$;

-- ---------------------------------------------------------------------------
-- Supabase API roles: anon reads only through api_v1 and cannot write.
-- Runs only where the role exists and is set up (Supabase); skipped on plain
-- PostgreSQL.
-- ---------------------------------------------------------------------------
DO $anon$
DECLARE
    n_api int;
    n_datasets int;
    n_withheld int;
    table_blocked boolean;
    write_blocked boolean;
    engine_blocked boolean;
    staging_hidden boolean;
    factor jsonb;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon')
       OR NOT has_schema_privilege('anon', 'api_v1', 'USAGE') THEN
        RAISE NOTICE 'Supabase anon role not set up: API access tests skipped';
        RETURN;
    END IF;
    -- the ingestion staging schema (stage 6) is private: no API role can see it or call its functions
    staging_hidden := NOT EXISTS (
        SELECT 1 FROM unnest(ARRAY['anon', 'authenticated']) AS r(name)
        WHERE EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r.name)
          AND (has_schema_privilege(r.name, 'ingestion', 'USAGE')
               OR has_function_privilege(r.name, 'ingestion.approve(bigint, text, text, boolean)', 'EXECUTE')
               OR has_table_privilege(r.name, 'ingestion.staged_record', 'SELECT')));
    EXECUTE 'SET LOCAL ROLE anon';
    SELECT count(*) INTO n_api FROM api_v1.materials;
    -- read the computed publication columns, not just a row count
    SELECT count(*), count(*) FILTER (WHERE value_withheld AND withheld_reason IS NOT NULL AND gwp_value IS NULL)
      INTO n_datasets, n_withheld FROM api_v1.datasets;
    factor := api_v1.material_factor('concrete-ready-mix-32mpa', 'AU-VIC', DATE '2026-12-31');
    BEGIN
        PERFORM count(*) FROM public.material;
        table_blocked := false;
    EXCEPTION WHEN insufficient_privilege THEN
        table_blocked := true;
    END;
    BEGIN
        INSERT INTO public.material (id, name, category_id, functional_unit)
        VALUES ('anon-test', 'Anon test', 'metals', 'kg');
        write_blocked := false;
    EXCEPTION WHEN insufficient_privilege THEN
        write_blocked := true;
    END;
    BEGIN
        PERFORM selection.select_coefficient('concrete-ready-mix-32mpa');
        engine_blocked := false;
    EXCEPTION WHEN insufficient_privilege THEN
        engine_blocked := true;
    END;
    EXECUTE 'RESET ROLE';
    INSERT INTO test_result VALUES
        ('anon (public API) can read api_v1.materials', n_api = 15, 'read ' || n_api || ' rows'),
        ('anon (public API) can read api_v1.datasets, including withheld values', n_datasets = 24 AND n_withheld = 2,
         'read ' || n_datasets || ' rows, ' || n_withheld || ' withheld'),
        ('anon (public API) can call api_v1.material_factor', factor ->> 'status' = 'selected', factor ->> 'status'),
        ('anon (public API) cannot read the public tables', table_blocked,
         CASE WHEN table_blocked THEN 'permission denied' ELSE 'read was allowed' END),
        ('anon (public API) cannot insert', write_blocked,
         CASE WHEN write_blocked THEN 'permission denied' ELSE 'insert was accepted' END),
        ('anon (public API) cannot call the selection engine directly', engine_blocked,
         CASE WHEN engine_blocked THEN 'permission denied' ELSE 'call was allowed' END),
        ('API roles cannot reach the ingestion staging schema', staging_hidden,
         CASE WHEN staging_hidden THEN 'no privileges' ELSE 'anon or authenticated has a privilege' END);
END
$anon$;

-- ---------------------------------------------------------------------------
-- Report
-- ---------------------------------------------------------------------------
\pset footer off
SELECT CASE WHEN passed THEN 'PASS' ELSE 'FAIL' END AS result, name, detail FROM test_result;

DO $$
DECLARE failed int; total int;
BEGIN
    SELECT count(*) FILTER (WHERE NOT passed), count(*) INTO failed, total FROM test_result;
    IF failed > 0 THEN
        RAISE EXCEPTION '% of % database tests failed', failed, total;
    END IF;
    RAISE NOTICE 'All % database tests passed', total;
END $$;

ROLLBACK;
