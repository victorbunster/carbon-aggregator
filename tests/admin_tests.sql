-- Administration and maintenance tests (stage 7), on a database built from
-- supabase/migrations/*.sql and supabase/seed.sql:
--
--   psql "<connection string>" -v ON_ERROR_STOP=1 -q -f tests/admin_tests.sql
--
-- Maintainer access, every administrative function, corrections that never
-- overwrite, complete history, monitoring and quality views, classification
-- codes. API calls are simulated by setting the request's JWT claims, as
-- PostgREST does. Role privileges are checked where the Supabase API roles
-- exist. Everything runs in a transaction that is rolled back.

BEGIN;

CREATE TEMP TABLE test_result (name text, passed boolean, detail text) ON COMMIT DROP;
CREATE TEMP TABLE t (k text PRIMARY KEY, v text) ON COMMIT DROP;  -- ids created by the tests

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

CREATE FUNCTION pg_temp.expect_eq(label text, query text, expected text) RETURNS void AS $$
DECLARE actual text;
BEGIN
    EXECUTE query INTO actual;
    INSERT INTO test_result VALUES (label, actual IS NOT DISTINCT FROM expected,
                                    'expected ' || coalesce(expected, 'NULL') || ', got ' || coalesce(actual, 'NULL'));
END $$ LANGUAGE plpgsql;

-- Act as an API user with this email (as PostgREST would after verifying the JWT).
CREATE FUNCTION pg_temp.as_user(p_email text, p_role text DEFAULT 'authenticated') RETURNS void AS $$
    SELECT set_config('request.jwt.claims', json_build_object('role', p_role, 'email', p_email)::text, true);
$$ LANGUAGE sql;

SELECT admin.add_maintainer('Maintainer@Example.org', 'Test Maintainer');
SELECT admin.add_maintainer('second@example.org', 'Second Maintainer');
SELECT admin.add_maintainer('former@example.org', 'Former Maintainer');
SELECT admin.remove_maintainer('former@example.org', 'left the project');

DO $tests$
DECLARE v jsonb; v_new text;
BEGIN
-- ---------------------------------------------------------------------------
-- Maintainer access
-- ---------------------------------------------------------------------------
PERFORM pg_temp.as_user('someone@example.org');
PERFORM pg_temp.expect_eq('whoami: a signed-in non-maintainer is not a maintainer',
  $q$SELECT admin_v1.whoami() ->> 'is_maintainer'$q$, 'false');
PERFORM pg_temp.expect_fail('a non-maintainer cannot correct a dataset',
  $q$SELECT admin_v1.correct_dataset('coef-0002', '{"declared_value": 1}', 'x')$q$, 'Maintainers only');
PERFORM pg_temp.expect_fail('a non-maintainer cannot approve a run',
  $q$SELECT admin_v1.approve_run(1)$q$, 'Maintainers only');
PERFORM pg_temp.expect_fail('a non-maintainer cannot read the monitoring overview',
  $q$SELECT admin_v1.overview()$q$, 'Maintainers only');
PERFORM pg_temp.as_user('former@example.org');
PERFORM pg_temp.expect_fail('a removed maintainer is refused',
  $q$SELECT admin_v1.withdraw_dataset('coef-0002', 'x')$q$, 'Maintainers only');
PERFORM pg_temp.as_user('maintainer@example.org', 'anon');
PERFORM pg_temp.expect_fail('a maintainer''s email without a signed-in session is refused',
  $q$SELECT admin_v1.withdraw_dataset('coef-0002', 'x')$q$, 'Maintainers only');
PERFORM pg_temp.as_user('MAINTAINER@example.org');
PERFORM pg_temp.expect_eq('whoami: a maintainer (email matched case-insensitively)',
  $q$SELECT admin_v1.whoami() ->> 'name'$q$, 'Test Maintainer');
PERFORM pg_temp.expect_eq('maintainer additions and removals are logged',
  $q$SELECT string_agg(action, ',' ORDER BY id) FROM admin.change_log WHERE entity_type = 'maintainer' AND entity_id = 'former@example.org'$q$,
  'maintainer added,maintainer removed');

-- ---------------------------------------------------------------------------
-- Corrections never overwrite
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_fail('a correction needs a reason',
  $q$SELECT admin_v1.correct_dataset('coef-0002', '{"declared_value": 250}', ' ')$q$, 'give a reason');
PERFORM pg_temp.expect_fail('the natural key cannot be corrected',
  $q$SELECT admin_v1.correct_dataset('coef-0002', '{"source_record_id": "x"}', 'r')$q$, 'cannot be corrected');
v := admin_v1.correct_dataset('coef-0002', '{"declared_value": 250}', 'Typo in the declared value');
v_new := v ->> 'new_coefficient_id';
INSERT INTO t VALUES ('corrected', v_new);
PERFORM pg_temp.expect_eq('correction: the old dataset is kept, unchanged, and superseded',
  $q$SELECT status || ' ' || declared_value || ' ' || (superseded_by = (SELECT v FROM t WHERE k = 'corrected')) || ' ' || status_reason
     FROM carbon_coefficient WHERE id = 'coef-0002'$q$, 'superseded 241 true Typo in the declared value');
PERFORM pg_temp.expect_eq('correction: the new dataset is active with the corrected and recomputed value',
  format($q$SELECT status || ' ' || declared_value || ' ' || gwp_value || ' ' || source_record_id || ' ' || source_document_id
            FROM carbon_coefficient WHERE id = %L$q$, v_new),
  (SELECT 'active 250 250 ' || source_record_id || ' ' || source_document_id FROM carbon_coefficient WHERE id = 'coef-0002'));
PERFORM pg_temp.expect_eq('correction: the modules are carried over',
  format($q$SELECT string_agg(module_code, ',' ORDER BY module_code) FROM carbon_coefficient_module WHERE coefficient_id = %L$q$, v_new),
  'A1,A2,A3');
PERFORM pg_temp.expect_eq('API: the superseded dataset stays retrievable by id, clearly marked',
  format($q$SELECT status || ' ' || (superseded_by = %L) || ' ' || status_reason FROM api_v1.datasets WHERE coefficient_id = 'coef-0002'$q$, v_new),
  'superseded true Typo in the declared value');
PERFORM pg_temp.expect_eq('selection: the superseded dataset is excluded on status, its correction is eligible',
  format($q$SELECT string_agg(c.coefficient_id || ':' || c.is_eligible, ',' ORDER BY c.coefficient_id)
            FROM selection.candidates('concrete-ready-mix-32mpa', 'AU-VIC', DATE '2026-12-31') c
            WHERE c.coefficient_id IN ('coef-0002', %L)$q$, v_new),
  (SELECT string_agg(x, ',' ORDER BY x) FROM unnest(ARRAY['coef-0002:false', v_new || ':true']) x));
PERFORM pg_temp.expect_fail('a superseded dataset cannot be corrected again',
  $q$SELECT admin_v1.correct_dataset('coef-0002', '{"declared_value": 260}', 'again')$q$, 'correct its active successor');
PERFORM pg_temp.expect_fail('a published value cannot be overwritten directly',
  $q$UPDATE carbon_coefficient SET declared_value = 1, gwp_value = 1 WHERE id = 'coef-0001'$q$, 'never overwritten');
PERFORM pg_temp.expect_fail('a dataset cannot be deleted',
  $q$DELETE FROM carbon_coefficient WHERE id = 'coef-0001'$q$, 'never deleted');
PERFORM pg_temp.expect_fail('a dataset''s modules cannot be changed',
  $q$DELETE FROM carbon_coefficient_module WHERE coefficient_id = 'coef-0001'$q$, 'never changed');
PERFORM pg_temp.expect_fail('a document cannot be deleted',
  $q$DELETE FROM source_document WHERE id = 'doc-epd-0001'$q$, 'never deleted');
PERFORM pg_temp.expect_fail('a superseded dataset cannot be made active again',
  $q$UPDATE carbon_coefficient SET status = 'active' WHERE id = 'coef-0002'$q$, 'cannot change from superseded to active');
PERFORM pg_temp.expect_fail('only one active dataset per source record and indicator',
  $q$INSERT INTO carbon_coefficient (id, material_id, source_document_id, source_record_id, geography_code, gwp_indicator,
       characterisation_method, system_boundary, data_specificity, declared_value, declared_quantity, declared_unit,
       gwp_value, unit)
     SELECT 'dup', material_id, source_document_id, source_record_id, geography_code, gwp_indicator,
       characterisation_method, system_boundary, data_specificity, declared_value, declared_quantity, declared_unit,
       gwp_value, unit FROM carbon_coefficient WHERE id = 'coef-0001'$q$, 'uq_coefficient_source_record');

-- ---------------------------------------------------------------------------
-- Withdrawal
-- ---------------------------------------------------------------------------
PERFORM admin_v1.withdraw_dataset('coef-0012', 'Custom factor replaced by an EPD');
PERFORM pg_temp.expect_eq('withdrawal: status and reason, record kept',
  $q$SELECT status || ' ' || status_reason || ' ' || declared_value FROM api_v1.datasets WHERE coefficient_id = 'coef-0012'$q$,
  'withdrawn Custom factor replaced by an EPD 10.9');
PERFORM pg_temp.expect_fail('withdrawing twice is refused',
  $q$SELECT admin_v1.withdraw_dataset('coef-0012', 'again')$q$, 'already withdrawn');
PERFORM pg_temp.expect_fail('a withdrawal needs a reason',
  $q$SELECT admin_v1.withdraw_dataset('coef-0011', '')$q$, 'give a reason');
PERFORM pg_temp.expect_fail('an unknown dataset gives not found',
  $q$SELECT admin_v1.withdraw_dataset('no-such-id', 'x')$q$, 'not found');
PERFORM pg_temp.expect_eq('withdrawing a document withdraws its active datasets',
  $q$SELECT admin_v1.withdraw_document('doc-pcf-0002', 'Withdrawn by the publisher') ->> 'coefficients_withdrawn'$q$, '1');
PERFORM pg_temp.expect_eq('the selection engine ignores withdrawn datasets',
  $q$SELECT selection.select_coefficient('insulation-glasswool-batt-r2-5') ->> 'status'$q$, 'no_compatible_dataset');

-- ---------------------------------------------------------------------------
-- Registry verification (distinct from the source's third-party verification)
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_eq('a correction is recorded as entered, not yet checked',
  format($q$SELECT (checked_by IS NULL) || ' ' || transcribed_by FROM coefficient_verification WHERE coefficient_id = %L$q$, v_new),
  'true Test Maintainer (correction of coef-0002)');
PERFORM pg_temp.expect_eq('quality: the unchecked correction is flagged',
  format($q$SELECT count(*) FROM admin.quality_issues WHERE check_name = 'unverified' AND entity_id = %L$q$, v_new), '1');
PERFORM pg_temp.expect_fail('the maintainer who made a correction cannot check it',
  format($q$SELECT admin_v1.verify_dataset(%L, 'EPD p. 12')$q$, v_new), 'someone other');
PERFORM pg_temp.as_user('second@example.org');
PERFORM admin_v1.verify_dataset(v_new, 'EPD-EXAMPLE-0001 p. 12, A1-A3', 'Value confirmed');
PERFORM pg_temp.expect_eq('a second maintainer records the check',
  format($q$SELECT checked_by || ' ' || result || ' ' || checked_against FROM api_v1.datasets d
            JOIN coefficient_verification v ON v.coefficient_id = d.coefficient_id WHERE d.coefficient_id = %L$q$, v_new),
  'Second Maintainer match EPD-EXAMPLE-0001 p. 12, A1-A3');
PERFORM pg_temp.expect_eq('API: the registry check is shown beside the source''s own verification',
  format($q$SELECT registry_checked_by || ' / ' || third_party_verified FROM api_v1.datasets WHERE coefficient_id = %L$q$, v_new),
  (SELECT 'Second Maintainer / ' || third_party_verified FROM source_document WHERE id = 'doc-epd-0001'));
PERFORM pg_temp.expect_eq('quality: the checked correction is no longer flagged',
  format($q$SELECT count(*) FROM admin.quality_issues WHERE check_name = 'unverified' AND entity_id = %L$q$, v_new), '0');
PERFORM pg_temp.as_user('maintainer@example.org');

-- ---------------------------------------------------------------------------
-- Document metadata
-- ---------------------------------------------------------------------------
PERFORM pg_temp.expect_fail('a document''s identity cannot be changed',
  $q$SELECT admin_v1.update_document('doc-epd-0005', '{"external_id": "X"}', 'r')$q$, 'cannot be changed');
PERFORM admin_v1.update_document('doc-epd-0005', '{"valid_until": "2032-02-27"}', 'Validity extended by the programme operator');
PERFORM pg_temp.expect_eq('document correction: value changed and logged with old and new values',
  $q$SELECT d.valid_until || ' ' || (l.details -> 'changes' -> 'valid_until' ->> 'old') || ' ' || l.reason
     FROM source_document d JOIN admin.change_log l ON l.entity_type = 'document' AND l.entity_id = d.id AND l.action = 'updated'
     WHERE d.id = 'doc-epd-0005'$q$, '2032-02-27 2027-02-27 Validity extended by the programme operator');
END
$tests$;

-- ---------------------------------------------------------------------------
-- History
-- ---------------------------------------------------------------------------
DO $tests$
DECLARE v_new text := (SELECT v FROM t WHERE k = 'corrected');
BEGIN
PERFORM pg_temp.expect_eq('history of the corrected dataset: created, superseded (with reason and person), corrected',
  $q$SELECT string_agg(action || ':' || actor || coalesce(':' || reason, ''), ' | ' ORDER BY occurred_at, action)
     FROM api_v1.dataset_history('coef-0002') WHERE entity_type = 'coefficient'$q$,
  'created:' || session_user || ' | corrected:Test Maintainer:Typo in the declared value | superseded:Test Maintainer:Typo in the declared value');
PERFORM pg_temp.expect_eq('history of the correction: corrected (linked to the old dataset), verified',
  format($q$SELECT string_agg(action || ':' || actor || ':' || coalesce(related_id, '-'), ' | ' ORDER BY occurred_at, action)
            FROM api_v1.dataset_history(%L) WHERE entity_type = 'coefficient' AND entity_id = %L$q$, v_new, v_new),
  'corrected:Test Maintainer:coef-0002 | verified:Second Maintainer:-');
PERFORM pg_temp.expect_eq('history includes the document''s events',
  $q$SELECT count(*) FROM api_v1.dataset_history('coef-0001') WHERE entity_type = 'document' AND entity_id = 'doc-epd-0001'$q$, '1');
PERFORM pg_temp.expect_eq('history of a withdrawn dataset',
  $q$SELECT action || ':' || reason FROM api_v1.dataset_history('coef-0017') WHERE action = 'withdrawn'$q$,
  'withdrawn:Withdrawn by the publisher');
PERFORM pg_temp.expect_eq('the public history never shows a maintainer''s email',
  $q$SELECT count(*) FROM api_v1.dataset_history('coef-0002') WHERE actor ~ '@'$q$, '0');
PERFORM pg_temp.expect_eq('every coefficient and document has a creation event',
  $q$SELECT (SELECT count(*) FROM carbon_coefficient c WHERE NOT EXISTS (SELECT 1 FROM admin.change_log l
              WHERE l.entity_type = 'coefficient' AND l.entity_id = c.id AND l.action IN ('created', 'imported', 'corrected', 'corrected (re-import)')))
          + (SELECT count(*) FROM source_document d WHERE NOT EXISTS (SELECT 1 FROM admin.change_log l
              WHERE l.entity_type = 'document' AND l.entity_id = d.id))$q$, '0');
PERFORM pg_temp.expect_eq('every status change is in the history',
  $q$SELECT count(*) FROM carbon_coefficient c WHERE c.status <> 'active' AND NOT EXISTS (SELECT 1 FROM admin.change_log l
       WHERE l.entity_type = 'coefficient' AND l.entity_id = c.id AND l.action = c.status)$q$, '0');
PERFORM pg_temp.expect_fail('the history is append-only',
  $q$UPDATE admin.change_log SET reason = 'x' WHERE id = (SELECT min(id) FROM admin.change_log)$q$, 'append-only');
PERFORM pg_temp.expect_fail('history of an unknown dataset gives not found',
  $q$SELECT * FROM api_v1.dataset_history('no-such-id')$q$, 'Unknown dataset');
END
$tests$;

-- ---------------------------------------------------------------------------
-- Staged runs: review, exclusion, approval and rejection through admin_v1
-- ---------------------------------------------------------------------------
DO $tests$
DECLARE v jsonb; v_run bigint; v_rec bigint; v_batch jsonb;
BEGIN
PERFORM pg_temp.as_user('maintainer@example.org');
v_batch := jsonb_build_object('data_source_id', 'custom', 'connector', 'test', 'connector_version', '1',
    'files', jsonb_build_array(jsonb_build_object('key', 'f1', 'location', 'custom.json', 'retrieved_at', '2026-12-17T00:00:00Z',
                                                  'sha256', repeat('a', 64), 'bytes', 10)),
    'records', jsonb_build_array(
        jsonb_build_object('file_key', 'f1', 'external_id', 'CUSTOM-TEST', 'version', '1', 'source_record_id', 'entry 1',
            'gwp_indicator', 'GWP-total', 'record_name', 'Test cement', 'material_id', 'cement-general-purpose',
            'extraction_method', 'manual entry', 'requires_review', true,
            'document', jsonb_build_object('id', 'doc-test-1', 'title', 'Test basis', 'url', 'https://example.org/basis',
                                           'retrieved_at', '2026-12-17T00:00:00Z'),
            'coefficient', jsonb_build_object('id', 'coef-test-1', 'source_record_name', 'Test cement', 'geography_code', 'AU',
                'characterisation_method', 'Estimate', 'system_boundary', 'cradle-to-gate', 'data_specificity', 'generic',
                'declared_value', 0.9, 'declared_value_unit', 'kgCO2e', 'declared_quantity', 1, 'declared_unit', 'kg',
                'gwp_value', 0.9, 'unit', 'kg', 'normalisation_factor', 1, 'modules', jsonb_build_array('A1', 'A2', 'A3'))),
        jsonb_build_object('file_key', 'f1', 'external_id', 'CUSTOM-TEST', 'version', '1', 'source_record_id', 'entry 2',
            'gwp_indicator', 'GWP-total', 'record_name', 'Unknown thing', 'extraction_method', 'manual entry',
            'requires_review', true,
            'document', jsonb_build_object('id', 'doc-test-1', 'title', 'Test basis', 'url', 'https://example.org/basis',
                                           'retrieved_at', '2026-12-17T00:00:00Z'),
            'coefficient', jsonb_build_object('id', 'coef-test-2', 'source_record_name', 'Unknown thing', 'geography_code', 'AU',
                'characterisation_method', 'Estimate', 'system_boundary', 'cradle-to-gate', 'data_specificity', 'generic',
                'declared_value', 5, 'declared_value_unit', 'kgCO2e', 'declared_quantity', 1, 'declared_unit', 'kg',
                'gwp_value', 5, 'unit', 'kg', 'normalisation_factor', 1, 'modules', jsonb_build_array('A1', 'A2', 'A3')))));
v := ingestion.stage(v_batch);
v_run := (v -> 'run' ->> 'id')::bigint;
PERFORM pg_temp.expect_eq('monitoring: a staged run is awaiting review',
  format($q$SELECT count(*) FROM admin.pending_reviews WHERE run_id = %s AND unmatched = 1$q$, v_run), '1');
PERFORM pg_temp.expect_eq('the review queue lists the unmatched record',
  $q$SELECT jsonb_path_query_array(admin_v1.review_queue(), '$[*].name') ->> 0$q$, 'Unknown thing');
v_rec := (SELECT id FROM ingestion.staged_record WHERE run_id = v_run AND source_record_id = 'entry 2');
PERFORM pg_temp.expect_fail('matching to an unknown material is refused (materials are never created)',
  format($q$SELECT admin_v1.match_record(%s, 'no-such-material')$q$, v_rec), 'unknown material');
PERFORM pg_temp.expect_fail('excluding a record needs a reason',
  format($q$SELECT admin_v1.exclude_record(%s, '')$q$, v_rec), 'give a reason');
PERFORM admin_v1.exclude_record(v_rec, 'Not a construction material');
PERFORM pg_temp.expect_eq('an excluded record is rejected and keeps its reason',
  format($q$SELECT change || ' ' || excluded_reason || ' ' || excluded_by FROM ingestion.staged_record WHERE id = %s$q$, v_rec),
  'rejected Not a construction material maintainer@example.org');
PERFORM pg_temp.expect_fail('approval needs the PDF and manual values confirmed as reviewed',
  format($q$SELECT admin_v1.approve_run(%s)$q$, v_run), 'need review');
v := admin_v1.approve_run(v_run, 'Checked against the basis document', true);
PERFORM pg_temp.expect_eq('approval publishes the run in the maintainer''s name',
  format($q$SELECT outcome || ' ' || reviewed_by || ' ' || (counts ->> 'published') FROM ingestion.import_run WHERE id = %s$q$, v_run),
  'approved maintainer@example.org 1');
PERFORM pg_temp.expect_eq('the excluded record is not published',
  $q$SELECT count(*) FROM carbon_coefficient WHERE id = 'coef-test-2'$q$, '0');
PERFORM pg_temp.expect_eq('an approved import records the registry check and its history',
  $q$SELECT v.result || ' ' || v.checked_by || ' / ' || (SELECT string_agg(action || ':' || actor, ',') FROM admin.change_log
       WHERE entity_type = 'coefficient' AND entity_id = 'coef-test-1')
     FROM coefficient_verification v WHERE v.coefficient_id = 'coef-test-1'$q$,
  'match Test Maintainer / imported:maintainer@example.org');
PERFORM pg_temp.expect_eq('the approval itself is in the audit log',
  format($q$SELECT action || ':' || actor || ':' || reason FROM admin.change_log WHERE entity_type = 'run' AND entity_id = '%s'$q$, v_run),
  'run approved:maintainer@example.org:Checked against the basis document');

-- a changed value in a re-import becomes a new dataset that supersedes the old one
v_batch := jsonb_set(jsonb_set(jsonb_set(v_batch, '{records}', jsonb_build_array(v_batch -> 'records' -> 0)),
                     '{records,0,coefficient,declared_value}', '0.95'), '{records,0,coefficient,gwp_value}', '0.95');
v_batch := jsonb_set(v_batch, '{records,0,coefficient,id}', '"coef-test-1b"');
v := ingestion.stage(v_batch);
v_run := (v -> 'run' ->> 'id')::bigint;
PERFORM pg_temp.expect_eq('re-import: the changed value is classified as changed',
  format($q$SELECT change FROM ingestion.staged_record WHERE run_id = %s$q$, v_run), 'changed');
PERFORM admin_v1.approve_run(v_run, NULL, true);
PERFORM pg_temp.expect_eq('re-import: the old dataset is superseded by the new one, not overwritten',
  $q$SELECT o.status || ' ' || o.declared_value || ' -> ' || n.status || ' ' || n.declared_value
     FROM carbon_coefficient o JOIN carbon_coefficient n ON n.id = o.superseded_by WHERE o.id = 'coef-test-1'$q$,
  'superseded 0.9 -> active 0.95');
v := ingestion.stage(v_batch);
PERFORM pg_temp.expect_eq('re-import of the same values: unchanged',
  $q$SELECT change FROM ingestion.staged_record WHERE run_id = (SELECT max(id) FROM ingestion.import_run)$q$, 'unchanged');
PERFORM admin.withdraw_coefficient('coef-test-1b', 'Basis document retracted', 'maintainer@example.org');
v := ingestion.stage(v_batch);
PERFORM pg_temp.expect_eq('re-import after a withdrawal: retired, not brought back',
  $q$SELECT change FROM ingestion.staged_record WHERE run_id = (SELECT max(id) FROM ingestion.import_run)$q$, 'retired');
PERFORM pg_temp.expect_fail('rejecting a run needs a reason',
  format($q$SELECT admin_v1.reject_run(%s, '')$q$, (SELECT max(id) FROM ingestion.import_run)), 'Give a reason');
PERFORM admin_v1.reject_run((SELECT max(id) FROM ingestion.import_run), 'Nothing to publish');
PERFORM pg_temp.expect_eq('a rejected run records who rejected it and why',
  $q$SELECT outcome || ' ' || reviewed_by || ' ' || review_note FROM ingestion.import_run WHERE id = (SELECT max(id) FROM ingestion.import_run)$q$,
  'rejected maintainer@example.org Nothing to publish');
END
$tests$;

-- ---------------------------------------------------------------------------
-- Monitoring and quality views
-- ---------------------------------------------------------------------------
DO $tests$
DECLARE v jsonb; v_out text;
BEGIN
PERFORM pg_temp.expect_eq('expiry: expired and expiring documents with active datasets',
  $q$SELECT string_agg(document_id || ':' || state, ',' ORDER BY document_id) FROM admin.document_expiry(90, DATE '2026-12-31')$q$,
  'doc-epd-0006:expired');
PERFORM pg_temp.expect_eq('expiry: a wider window finds documents expiring later',
  $q$SELECT string_agg(document_id, ',' ORDER BY valid_until) FROM admin.document_expiry(300, DATE '2026-12-31')$q$,
  'doc-epd-0006,doc-pcf-0001');
PERFORM pg_temp.expect_eq('quality: an expired document with active datasets',
  $q$SELECT string_agg(entity_id, ',') FROM admin.quality_issues WHERE check_name = 'expired_active'$q$, 'doc-epd-0006');
PERFORM pg_temp.expect_eq('quality: PCFs without a PCR',
  $q$SELECT string_agg(entity_id, ',' ORDER BY entity_id) FROM admin.quality_issues WHERE check_name = 'missing_pcr'$q$, 'doc-pcf-0001');
PERFORM pg_temp.expect_eq('quality: a document missing its URL',
  $q$SELECT count(*) FROM admin.quality_issues WHERE check_name = 'missing_url'$q$, '0');
PERFORM pg_temp.as_user('maintainer@example.org');
v := admin_v1.correct_dataset('coef-0021', '{"declared_value": 3050}', 'Test: a value ten times too high');
v_out := v ->> 'new_coefficient_id';
PERFORM pg_temp.expect_eq('quality: a value far from the others for the same material, unit, indicator and modules',
  format($q$SELECT count(*) FROM admin.quality_issues WHERE check_name = 'outlier' AND entity_id = %L$q$, v_out), '1');
PERFORM pg_temp.expect_eq('quality: values within range are not flagged',
  $q$SELECT count(*) FROM admin.quality_issues WHERE check_name = 'outlier' AND entity_id = 'coef-0001'$q$, '0');
PERFORM ingestion.record_failure('nabers', 'nabers', '0.1.0', '{}', 'HTTP 503 from the publication page');
PERFORM pg_temp.expect_eq('monitoring: a failed run is reported',
  $q$SELECT string_agg(data_source_id || ': ' || error, ',') FROM admin.failed_runs$q$, 'nabers: HTTP 503 from the publication page');
PERFORM pg_temp.expect_eq('monitoring: last successful and failed import per source',
  $q$SELECT (last_failed_at IS NOT NULL) || ' ' || (last_successful_run_at IS NULL) FROM admin.import_status WHERE data_source_id = 'nabers'$q$,
  'true true');
v := admin_v1.overview(90);
PERFORM pg_temp.expect_eq('monitoring report: failures, reviews, expiry and quality in one document',
  format($q$SELECT %L::jsonb -> 'failed_runs' -> 0 ->> 'data_source_id' || ' ' || jsonb_array_length(%L::jsonb -> 'pending_reviews')
            || ' ' || (%L::jsonb -> 'quality_counts' ->> 'expired_active')$q$, v, v, v),
  'nabers 0 1');
PERFORM ingestion.stage('{"data_source_id": "nabers", "connector": "nabers", "connector_version": "0.1.0"}');
PERFORM pg_temp.expect_eq('monitoring: a failure is resolved by a later successful run',
  $q$SELECT count(*) FROM admin.failed_runs$q$, '0');
END
$tests$;

-- ---------------------------------------------------------------------------
-- Classification codes
-- ---------------------------------------------------------------------------
DO $tests$
BEGIN
PERFORM pg_temp.as_user('maintainer@example.org');
PERFORM admin_v1.set_classification('concrete-ready-mix-32mpa', 'IFC', 'IFC4.3 ADD2', 'IfcMaterial:concrete', 'Concrete', 'Test mapping');
PERFORM pg_temp.expect_eq('API: a material''s classification codes (additive field)',
  $q$SELECT classifications -> 0 ->> 'scheme' || ' ' || (classifications -> 0 ->> 'scheme_version') || ' ' || (classifications -> 0 ->> 'code')
     FROM api_v1.materials WHERE id = 'concrete-ready-mix-32mpa'$q$, 'IFC IFC4.3 ADD2 IfcMaterial:concrete');
PERFORM pg_temp.expect_eq('API: materials without codes have an empty list',
  $q$SELECT classifications::text FROM api_v1.materials WHERE id = 'glass-float-clear'$q$, '[]');
PERFORM pg_temp.expect_eq('API: the classification list',
  $q$SELECT count(*) FROM api_v1.material_classifications WHERE scheme = 'IFC'$q$, '1');
PERFORM pg_temp.expect_fail('only Uniclass, NATSPEC and IFC',
  $q$SELECT admin_v1.set_classification('concrete-ready-mix-32mpa', 'OmniClass', '2012', '23-13', NULL, NULL)$q$, 'scheme_check');
PERFORM admin_v1.remove_classification('concrete-ready-mix-32mpa', 'IFC', 'IfcMaterial:concrete', 'Test');
PERFORM pg_temp.expect_eq('classification changes are logged',
  $q$SELECT string_agg(action, ',' ORDER BY id) FROM admin.change_log WHERE entity_type = 'material' AND entity_id = 'concrete-ready-mix-32mpa'$q$,
  'classification set,classification removed');
PERFORM pg_temp.expect_eq('the search API still works with the added field',
  $q$SELECT count(*) > 0 FROM api_v1.search_materials('concrete')$q$, 'true');
PERFORM pg_temp.expect_eq('the datasets API still works with the added fields',
  $q$SELECT count(*) > 0 FROM api_v1.material_datasets('concrete-ready-mix-32mpa')$q$, 'true');
END
$tests$;

-- ---------------------------------------------------------------------------
-- Role privileges (Supabase API roles; skipped on plain PostgreSQL)
-- ---------------------------------------------------------------------------
DO $roles$
DECLARE anon_blocked boolean; auth_refused boolean; auth_tables_blocked boolean; auth_internal_blocked boolean;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon')
       OR NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
        RAISE NOTICE 'Supabase API roles not set up: role privilege tests skipped';
        RETURN;
    END IF;
    PERFORM pg_temp.as_user(NULL, 'anon');
    EXECUTE 'SET LOCAL ROLE anon';
    BEGIN PERFORM admin_v1.whoami(); anon_blocked := false;
    EXCEPTION WHEN insufficient_privilege THEN anon_blocked := true; END;
    EXECUTE 'RESET ROLE';

    PERFORM pg_temp.as_user('someone@example.org');
    EXECUTE 'SET LOCAL ROLE authenticated';
    BEGIN PERFORM admin_v1.withdraw_dataset('coef-0001', 'x'); auth_refused := false;
    EXCEPTION WHEN others THEN auth_refused := strpos(SQLERRM, 'Maintainers only') > 0; END;
    BEGIN UPDATE public.carbon_coefficient SET status = 'withdrawn' WHERE id = 'coef-0001'; auth_tables_blocked := false;
    EXCEPTION WHEN insufficient_privilege THEN auth_tables_blocked := true; END;
    BEGIN PERFORM admin.withdraw_coefficient('coef-0001', 'x', 'me'); auth_internal_blocked := false;
    EXCEPTION WHEN insufficient_privilege THEN auth_internal_blocked := true; END;
    EXECUTE 'RESET ROLE';

    INSERT INTO test_result VALUES
        ('anon cannot reach the maintainer API', anon_blocked, CASE WHEN anon_blocked THEN 'permission denied' ELSE 'allowed' END),
        ('a signed-in non-maintainer is refused by the maintainer API', auth_refused, CASE WHEN auth_refused THEN '403' ELSE 'not refused' END),
        ('a signed-in user cannot write the tables directly', auth_tables_blocked, CASE WHEN auth_tables_blocked THEN 'permission denied' ELSE 'allowed' END),
        ('a signed-in user cannot call the internal admin functions', auth_internal_blocked, CASE WHEN auth_internal_blocked THEN 'permission denied' ELSE 'allowed' END),
        ('API roles cannot read the change log or maintainer list directly',
         NOT has_table_privilege('authenticated', 'admin.change_log', 'SELECT') AND NOT has_table_privilege('anon', 'admin.maintainer', 'SELECT')
         AND NOT has_schema_privilege('anon', 'admin', 'USAGE'), 'no privileges');
END
$roles$;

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
        RAISE EXCEPTION '% of % administration tests failed', failed, total;
    END IF;
    RAISE NOTICE 'All % administration tests passed', total;
END $$;

ROLLBACK;
