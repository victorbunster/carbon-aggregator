-- Tests for the real dataset in a production-like database.
--
-- Run against a database built from supabase/migrations/*.sql and
-- supabase/real_data.sql (never the sample seed):
--
--   psql "<connection string>" -v ON_ERROR_STOP=1 -q -f tests/real_data_tests.sql
--
-- General checks hold for any version of the real dataset. Spot checks use
-- values from the NABERS National Material Emission Factors Database v2026.3
-- ("Default (uncertainty adjusted)" column), the AusLCI V48 carbon emission
-- factors, 15 EPD Australasia EPDs and 10 Rebuilt PCFs; update them when those
-- releases are superseded or the EPDs and PCFs expire. Changes made here are
-- rolled back.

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
PERFORM pg_temp.expect_eq('NABERS: reinforcing steel declared 3650 per tonne, normalised to 3.65 kgCO2e/kg',
  $q$SELECT declared_value::text || ' ' || declared_unit || ' / ' || gwp_value::text || ' ' || gwp_unit
     FROM api_v1.datasets WHERE material_id = 'steel-reinforcing' AND data_source_id = 'nabers-nmef'$q$, '3650 t / 3.65 kgCO2e/kg');
PERFORM pg_temp.expect_eq('NABERS: softwood 349 kgCO2e/m3, declared as published',
  $q$SELECT declared_value::text || ' ' || declared_unit FROM api_v1.datasets
     WHERE material_id = 'timber-softwood' AND data_source_id = 'nabers-nmef'$q$, '349 m3');
PERFORM pg_temp.expect_eq('NABERS: selected where no EPD applies (concrete over 40 to 50 MPa in Victoria; the EPDs are NSW and SA)',
  $q$SELECT pg_temp.factor('concrete-in-situ-40-50mpa', location => 'AU-VIC') -> 'selected' ->> 'source_type'$q$, 'NABERS');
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
PERFORM pg_temp.expect_eq('AusLCI: three general purpose cement processes, the highest imported clinker (0.974)',
  $q$SELECT count(*)::text || ' / ' || max(gwp_value)::text FROM api_v1.datasets
     WHERE material_id = 'cement-general-purpose' AND data_source_id = 'auslci' AND gwp_indicator = 'GWP-GHG'$q$, '3 / 0.974');
PERFORM pg_temp.expect_eq('AusLCI: GWP-total of hardwood poles includes stored biogenic carbon (-698)',
  $q$SELECT pg_temp.factor('timber-poles-hardwood', 'GWP-total') -> 'selected' ->> 'gwp_value'$q$, '-698');
PERFORM pg_temp.expect_eq('AusLCI: attribution returned',
  $q$SELECT pg_temp.factor('plasterboard-10mm', 'GWP-fossil') -> 'selected' ->> 'attribution'$q$,
  'Source: AusLCI, Australian Life Cycle Assessment Society (www.auslci.com.au)');

-- ---------------------------------------------------------------------------
-- EPD Australasia spot checks

PERFORM pg_temp.expect_eq('EPD: 15 EPDs, 16 products, GWP-total and GWP-GHG each',
  $q$SELECT count(DISTINCT source_identifier)::text || ' / ' || count(DISTINCT product_id)::text || ' / ' || count(*)::text
     FROM api_v1.datasets WHERE data_source_id = 'epd-australasia'$q$, '15 / 16 / 32');
PERFORM pg_temp.expect_eq('EPD: outranks NABERS and AusLCI (rebar: InfraBuild 500N, 1.06 kgCO2e/kg or 1060 per tonne)',
  $q$SELECT (pg_temp.factor('steel-reinforcing') -> 'selected' ->> 'source_type') || ' '
          || (pg_temp.factor('steel-reinforcing') -> 'selected' ->> 'gwp_value') || ' / '
          || (pg_temp.factor('steel-reinforcing', unit => 't') -> 'selected' ->> 'gwp_value')$q$, 'EPD 1.06 / 1060');
PERFORM pg_temp.expect_eq('EPD: outranks AusLCI even when lower (GP cement: Boral 0.901, not AusLCI 0.974)',
  $q$SELECT pg_temp.factor('cement-general-purpose') -> 'selected' ->> 'gwp_value'$q$, '0.901');
PERFORM pg_temp.expect_eq('EPD: a state EPD is selected in its own state (50 MPa: Holcim in SA, Heidelberg in NSW)',
  $q$SELECT (pg_temp.factor('concrete-in-situ-40-50mpa', location => 'AU-SA') -> 'selected' ->> 'gwp_value') || ' / '
          || (pg_temp.factor('concrete-in-situ-40-50mpa', location => 'AU-NSW') -> 'selected' ->> 'gwp_value')$q$, '363.8 / 257');
PERFORM pg_temp.expect_eq('EPD: two brick EPDs; the default is the highest (Horsley Park, 0.192)',
  $q$SELECT pg_temp.factor('masonry-clay-brick') -> 'selected' ->> 'product_name'$q$, 'Clay bricks, Horsley Park Plant 1 (NSW)');
PERFORM pg_temp.expect_eq('EPD: the designer can choose the other product (Wollert, 0.182)',
  $q$SELECT api_v1.material_factor('masonry-clay-brick', 'AU-NSW', DATE '2026-12-31', 'GWP-GHG',
                                   product_id => 'prd-brickworks-wollert-bricks') -> 'selected' ->> 'gwp_value'$q$, '0.182');
PERFORM pg_temp.expect_eq('EPD: GWP-total of timber includes stored biogenic carbon (Timberlink softwood, -711)',
  $q$SELECT pg_temp.factor('timber-softwood', 'GWP-total') -> 'selected' ->> 'gwp_value'$q$, '-711');
PERFORM pg_temp.expect_eq('EPD: an expired EPD is not selected (COLORBOND, valid until 2028-03-20; both of its rows count as expired)',
  $q$SELECT (pg_temp.factor('steel-sheet-painted', on_date => DATE '2028-03-21') -> 'excluded_by_reason' ->> 'expired') || ' '
          || (pg_temp.factor('steel-sheet-painted', on_date => DATE '2028-03-21') -> 'selected' ->> 'source_type')$q$, '2 NABERS');
PERFORM pg_temp.expect_eq('EPD: the EPD Australasia attribution is returned',
  $q$SELECT pg_temp.factor('fibre-cement-board') -> 'selected' ->> 'attribution'$q$, 'Source: EPD Australasia (epd-australasia.com)');

-- ---------------------------------------------------------------------------
-- Rebuilt PCF spot checks

PERFORM pg_temp.expect_eq('PCF: 10 Rebuilt reports, 10 products, GWP-fossil only',
  $q$SELECT count(DISTINCT source_identifier)::text || ' / ' || count(DISTINCT product_id)::text || ' / '
          || string_agg(DISTINCT gwp_indicator, ',') || ' / ' || min(source_type)
     FROM api_v1.datasets WHERE data_source_id = 'rebuilt'$q$, '10 / 10 / GWP-fossil / PCF');
PERFORM pg_temp.expect_eq('PCF: clay brick GWP-fossil resolves to the highest of three PCFs (Krause Emperor, 343.67 per tonne)',
  $q$SELECT (pg_temp.factor('masonry-clay-brick', 'GWP-fossil') -> 'selected' ->> 'gwp_value') || ' / '
          || (pg_temp.factor('masonry-clay-brick', 'GWP-fossil', unit => 't') -> 'selected' ->> 'gwp_value')$q$, '0.34367 / 343.67');
PERFORM pg_temp.expect_eq('PCF: the designer can choose another block (BCP Grey Block, 0.14 per kg as published)',
  $q$SELECT api_v1.material_factor('masonry-concrete-block', 'AU-NSW', DATE '2026-12-31', 'GWP-fossil',
                                   product_id => 'prd-bcp-grey-block') -> 'selected' ->> 'gwp_value'$q$, '0.14');
PERFORM pg_temp.expect_eq('PCF: a GWP-GHG request is still answered by the EPDs, not the fossil-only PCFs',
  $q$SELECT pg_temp.factor('masonry-clay-brick') -> 'selected' ->> 'source_type'$q$, 'EPD');
PERFORM pg_temp.expect_eq('PCF: per m3 value used as published (Crafted Hardwoods Blackbutt, LVL, 471.6)',
  $q$SELECT pg_temp.factor('timber-lvl', 'GWP-fossil') -> 'selected' ->> 'gwp_value'$q$, '471.6');
PERFORM pg_temp.expect_eq('PCF: the Rebuilt attribution and product page are returned',
  $q$SELECT (pg_temp.factor('timber-lvl', 'GWP-fossil') -> 'selected' ->> 'attribution') || ' / '
          || (pg_temp.factor('timber-lvl', 'GWP-fossil') -> 'selected' ->> 'source_url')$q$,
  'Source: Rebuilt (rebuilt.eco), verified Product Carbon Footprint / https://rebuilt.eco/product/0741e9e9-e109-48ca-a50f-6dcf0a58f805');

-- ---------------------------------------------------------------------------
-- Registry check and change history (stage 7)
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('every record carries its registry check (transcribed, checked, result match)',
  $q$SELECT count(*) || ' ' || count(checked_by) || ' ' || string_agg(DISTINCT result, ',')
     FROM coefficient_verification$q$, '229 229 match');
PERFORM pg_temp.expect_eq('API: the registry check is shown with each dataset',
  $q$SELECT count(*) FROM api_v1.datasets WHERE registry_check_result = 'match' AND registry_checked_on IS NOT NULL$q$, '229');
PERFORM pg_temp.expect_eq('history: every record and document was imported from the curated dataset, with a reason',
  $q$SELECT entity_type || ':' || count(*) FROM admin.change_log
     WHERE actor = 'real dataset (real_data/registry.json)' AND action = 'imported' AND reason IS NOT NULL
     GROUP BY entity_type ORDER BY entity_type$q$, 'coefficient:229');
PERFORM pg_temp.expect_eq('history: documents too',
  $q$SELECT count(*) FROM admin.change_log WHERE entity_type = 'document' AND actor = 'real dataset (real_data/registry.json)'$q$, '28');
PERFORM pg_temp.expect_eq('history: the load leaves no context behind',
  $q$SELECT coalesce(admin.context('actor'), 'none')$q$, 'none');
PERFORM pg_temp.expect_eq('quality: no record without a registry check',
  $q$SELECT count(*) FROM admin.quality_issues WHERE check_name = 'unverified'$q$, '0');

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
