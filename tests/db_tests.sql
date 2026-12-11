-- Database tests for the schema and sample data.
--
-- Run against a database that has schema.sql, reference_data.sql and
-- sample_data/seed.sql loaded:
--
--   psql -d <db> -v ON_ERROR_STOP=1 -f tests/db_tests.sql
--
-- Each test prints PASS or FAIL. The script raises an error (non-zero exit with
-- ON_ERROR_STOP) if any test fails. Everything runs inside a transaction that
-- is rolled back, so the database is left unchanged.

BEGIN;

CREATE TEMP TABLE test_result (name text, passed boolean, detail text) ON COMMIT DROP;

-- A statement that must be rejected by the schema.
CREATE FUNCTION pg_temp.expect_fail(label text, stmt text) RETURNS void AS $$
BEGIN
    BEGIN
        EXECUTE stmt;
        INSERT INTO test_result VALUES (label, false, 'statement was accepted');
    EXCEPTION WHEN others THEN
        INSERT INTO test_result VALUES (label, true, SQLSTATE || ' ' || left(SQLERRM, 80));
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

-- Selection query from docs/data-model.md section 7, with the validity filter
-- fixed at a date so the result does not change over time.
CREATE TEMP VIEW preferred AS
SELECT DISTINCT ON (material_id) material_id, coefficient_id
FROM v_coefficient
WHERE status = 'active'
  AND (valid_until IS NULL OR valid_until >= DATE '2026-12-01')
  AND gwp_indicator = 'GWP-total'
  AND modules = ARRAY['A1','A2','A3']
ORDER BY material_id, is_australian DESC, source_priority, publication_date DESC, coefficient_id;

DO $tests$
BEGIN

-- ---------------------------------------------------------------------------
-- Sample data loaded as expected
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('20 coefficients loaded', 'SELECT count(*) FROM carbon_coefficient', '20');
PERFORM pg_temp.expect_eq('15 materials loaded', 'SELECT count(*) FROM material', '15');
PERFORM pg_temp.expect_eq('view returns one row per coefficient', 'SELECT count(*) FROM v_coefficient', '20');
PERFORM pg_temp.expect_eq('every coefficient covers at least one module',
  'SELECT count(*) FROM v_coefficient WHERE modules IS NULL', '0');
PERFORM pg_temp.expect_eq('five source types in priority order',
  $q$SELECT string_agg(code, ' > ' ORDER BY priority_rank) FROM source_type$q$,
  'EPD > PCF > NABERS > AUSLCI > CUSTOM');
PERFORM pg_temp.expect_eq('brick EPD reported as expired',
  $q$SELECT string_agg(coefficient_id, ',') FROM v_coefficient WHERE valid_until < DATE '2026-12-01'$q$,
  'coef-0013');

-- ---------------------------------------------------------------------------
-- Selection query from docs/data-model.md section 7 (view defined above)
-- ---------------------------------------------------------------------------


PERFORM pg_temp.expect_eq('selection returns 8 materials', 'SELECT count(*) FROM preferred', '8');
PERFORM pg_temp.expect_eq('Australian EPD beats custom fallback (cement)',
  $q$SELECT coefficient_id FROM preferred WHERE material_id = 'cement-general-purpose'$q$, 'coef-0005');
PERFORM pg_temp.expect_eq('Australian NABERS beats custom fallback (aluminium)',
  $q$SELECT coefficient_id FROM preferred WHERE material_id = 'aluminium-extrusion'$q$, 'coef-0011');
PERFORM pg_temp.expect_eq('no custom value selected while Australian data exists',
  $q$SELECT count(*) FROM preferred p JOIN v_coefficient v USING (coefficient_id) WHERE v.source_type = 'CUSTOM'$q$, '0');

-- ---------------------------------------------------------------------------
-- Constraints reject invalid data
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_fail('unit differs from material functional unit',
  $q$INSERT INTO carbon_coefficient (id, material_id, source_document_id, geography_code, gwp_indicator,
     characterisation_method, system_boundary, data_specificity, declared_value, declared_quantity, declared_unit,
     gwp_value, unit) VALUES ('x1','steel-reinforcing-bar','doc-epd-0004','AU','GWP-total','m','cradle-to-gate',
     'product',1240,1,'m3',1240,'m3')$q$);
PERFORM pg_temp.expect_fail('product belongs to a different material',
  $q$INSERT INTO carbon_coefficient (id, material_id, product_id, source_document_id, geography_code, gwp_indicator,
     characterisation_method, system_boundary, data_specificity, declared_value, declared_quantity, declared_unit,
     gwp_value, unit) VALUES ('x2','cement-general-purpose','prd-reo-d500n','doc-epd-0004','AU','GWP-total','m',
     'cradle-to-gate','product',1,1,'kg',1,'kg')$q$);
PERFORM pg_temp.expect_fail('normalised value inconsistent with declared value',
  $q$INSERT INTO carbon_coefficient (id, material_id, source_document_id, geography_code, gwp_indicator,
     characterisation_method, system_boundary, data_specificity, declared_value, declared_value_unit,
     declared_quantity, declared_unit, gwp_value, unit, normalisation_factor) VALUES ('x3','steel-reinforcing-bar',
     'doc-epd-0004','AU','GWP-total','m','cradle-to-gate','product',1.24,'tCO2e',1,'t',1240,'kg',0.001)$q$);
PERFORM pg_temp.expect_fail('unknown geography',
  $q$INSERT INTO carbon_coefficient (id, material_id, source_document_id, geography_code, gwp_indicator,
     characterisation_method, system_boundary, data_specificity, declared_value, declared_quantity, declared_unit,
     gwp_value, unit) VALUES ('x4','steel-reinforcing-bar','doc-epd-0004','XX','GWP-total','m','cradle-to-gate',
     'product',1,1,'kg',1,'kg')$q$);
PERFORM pg_temp.expect_fail('unknown GWP indicator',
  $q$INSERT INTO carbon_coefficient (id, material_id, source_document_id, geography_code, gwp_indicator,
     characterisation_method, system_boundary, data_specificity, declared_value, declared_quantity, declared_unit,
     gwp_value, unit) VALUES ('x5','steel-reinforcing-bar','doc-epd-0004','AU','GWP-made-up','m','cradle-to-gate',
     'product',1,1,'kg',1,'kg')$q$);
PERFORM pg_temp.expect_fail('zero declared quantity',
  $q$INSERT INTO carbon_coefficient (id, material_id, source_document_id, geography_code, gwp_indicator,
     characterisation_method, system_boundary, data_specificity, declared_value, declared_quantity, declared_unit,
     gwp_value, unit) VALUES ('x6','steel-reinforcing-bar','doc-epd-0004','AU','GWP-total','m','cradle-to-gate',
     'product',1,0,'kg',1,'kg')$q$);
PERFORM pg_temp.expect_fail('invalid data_specificity',
  $q$INSERT INTO carbon_coefficient (id, material_id, source_document_id, geography_code, gwp_indicator,
     characterisation_method, system_boundary, data_specificity, declared_value, declared_quantity, declared_unit,
     gwp_value, unit) VALUES ('x7','steel-reinforcing-bar','doc-epd-0004','AU','GWP-total','m','cradle-to-gate',
     'excellent',1,1,'kg',1,'kg')$q$);
PERFORM pg_temp.expect_fail('unknown life-cycle module',
  $q$INSERT INTO carbon_coefficient_module VALUES ('coef-0007','A9')$q$);
PERFORM pg_temp.expect_fail('duplicate document version (natural key)',
  $q$INSERT INTO source_document (id, data_source_id, external_id, title, version)
     VALUES ('dup','epd-australasia','EPD-EXAMPLE-0004','dup','1.0')$q$);
PERFORM pg_temp.expect_fail('validity ends before it starts',
  $q$INSERT INTO source_document (id, data_source_id, external_id, title, version, valid_from, valid_until)
     VALUES ('bad','epd-australasia','EPD-X','x','1','2025-01-01','2024-01-01')$q$);
PERFORM pg_temp.expect_fail('invalid redistribution value',
  $q$INSERT INTO data_source (id, source_type, name, publisher, redistribution)
     VALUES ('bad','EPD','x','x','maybe')$q$);
PERFORM pg_temp.expect_fail('unsupported normalised unit',
  $q$INSERT INTO material (id, name, category_id, functional_unit) VALUES ('pipe','Pipe','metals','m')$q$);
PERFORM pg_temp.expect_fail('duplicate source priority rank',
  $q$INSERT INTO source_type VALUES ('OTHER','Other',1,NULL)$q$);

END $tests$;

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
