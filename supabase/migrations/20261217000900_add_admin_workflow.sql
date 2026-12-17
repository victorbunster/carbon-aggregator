-- =============================================================================
-- Stage 7 (part 2): review and correction workflow, monitoring and quality
-- views, and the maintainer API (schema admin_v1).
--
-- - Import approval (stage 6) now follows the correction rule: a changed value
--   becomes a new coefficient that supersedes the published one, which is
--   kept. Withdrawn or superseded records are not brought back by an import.
--   Approval records the registry check (coefficient_verification) and writes
--   the change history.
-- - Records of a staged run can be excluded with a reason before approval.
-- - Maintainers correct and withdraw published datasets, fix document
--   metadata, record checks and manage classification codes through
--   functions that enforce the workflow and log who, what, when and why.
-- - Monitoring: import status per source, failed runs, runs awaiting review,
--   expiring and expired documents. Quality: missing metadata, expired
--   documents with active datasets, outliers, unverified records.
-- - admin_v1: the same functions over the REST API, for signed-in maintainers
--   only (Supabase Auth, matched against admin.maintainer).
-- =============================================================================

-- -----------------------------------------------------------------------------
-- Staging: exclusions and records that were retired by a maintainer
-- -----------------------------------------------------------------------------
ALTER TABLE ingestion.staged_record
    ADD COLUMN excluded_by     text,
    ADD COLUMN excluded_reason text,
    ADD CONSTRAINT ck_staged_record_exclusion CHECK ((excluded_by IS NULL) = (excluded_reason IS NULL));
ALTER TABLE ingestion.staged_record DROP CONSTRAINT staged_record_change_check;
ALTER TABLE ingestion.staged_record ADD CONSTRAINT staged_record_change_check
    CHECK (change IN ('new', 'changed', 'unchanged', 'unmatched', 'rejected', 'retired'));
COMMENT ON COLUMN ingestion.staged_record.change IS
    'new, changed, unchanged, unmatched (review queue), rejected (errors or excluded), retired (the published record was withdrawn or superseded: not brought back by an import)';

-- Status is no longer compared: it is handled by classify().
CREATE OR REPLACE FUNCTION ingestion.coefficient_diff(p_staged jsonb, p_material text, p_product_name text,
                                                      p_published_id text) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
    WITH pub AS (
        SELECT c.*, p.name AS product_name,
               (SELECT array_agg(m.module_code ORDER BY m.module_code)
                FROM public.carbon_coefficient_module m WHERE m.coefficient_id = c.id) AS modules
        FROM public.carbon_coefficient c
        LEFT JOIN public.product p ON p.id = c.product_id
        WHERE c.id = p_published_id
    ),
    pairs (field, old, new, same) AS (
        SELECT 'material_id', to_jsonb(pub.material_id), to_jsonb(p_material), pub.material_id IS NOT DISTINCT FROM p_material FROM pub
        UNION ALL SELECT 'product', to_jsonb(pub.product_name), to_jsonb(p_product_name), pub.product_name IS NOT DISTINCT FROM p_product_name FROM pub
        UNION ALL SELECT 'geography_code', to_jsonb(pub.geography_code), p_staged -> 'geography_code', pub.geography_code = p_staged ->> 'geography_code' FROM pub
        UNION ALL SELECT 'declared_value', to_jsonb(pub.declared_value), p_staged -> 'declared_value', pub.declared_value = (p_staged ->> 'declared_value')::numeric FROM pub
        UNION ALL SELECT 'declared_value_unit', to_jsonb(pub.declared_value_unit), p_staged -> 'declared_value_unit', pub.declared_value_unit = p_staged ->> 'declared_value_unit' FROM pub
        UNION ALL SELECT 'declared_quantity', to_jsonb(pub.declared_quantity), p_staged -> 'declared_quantity', pub.declared_quantity = (p_staged ->> 'declared_quantity')::numeric FROM pub
        UNION ALL SELECT 'declared_unit', to_jsonb(pub.declared_unit), p_staged -> 'declared_unit', pub.declared_unit = p_staged ->> 'declared_unit' FROM pub
        UNION ALL SELECT 'gwp_value', to_jsonb(pub.gwp_value), p_staged -> 'gwp_value', pub.gwp_value = (p_staged ->> 'gwp_value')::numeric FROM pub
        UNION ALL SELECT 'unit', to_jsonb(pub.unit), p_staged -> 'unit', pub.unit = p_staged ->> 'unit' FROM pub
        UNION ALL SELECT 'data_specificity', to_jsonb(pub.data_specificity), p_staged -> 'data_specificity', pub.data_specificity = p_staged ->> 'data_specificity' FROM pub
        UNION ALL SELECT 'system_boundary', to_jsonb(pub.system_boundary), p_staged -> 'system_boundary', pub.system_boundary = p_staged ->> 'system_boundary' FROM pub
        UNION ALL SELECT 'modules', to_jsonb(pub.modules), p_staged -> 'modules',
                         pub.modules = ARRAY(SELECT jsonb_array_elements_text(p_staged -> 'modules') ORDER BY 1) FROM pub
    )
    SELECT coalesce(jsonb_object_agg(field, jsonb_build_object('published', old, 'staged', new)) FILTER (WHERE NOT coalesce(same, false)),
                    '{}'::jsonb)
    FROM pairs
$$;

-- The published coefficient a staged record corresponds to: the active one for
-- its natural key, otherwise the most recent (superseded or withdrawn).
CREATE FUNCTION ingestion.published_for(p_document_id text, p_source_record_id text, p_indicator text)
RETURNS TABLE (id text, status text)
LANGUAGE sql STABLE SET search_path = '' AS $$
    SELECT c.id, c.status FROM public.carbon_coefficient c
    WHERE c.source_document_id = p_document_id AND c.source_record_id = p_source_record_id
      AND c.gwp_indicator = p_indicator
    ORDER BY c.status = 'active' DESC, c.created_at DESC, c.id
    LIMIT 1
$$;

CREATE OR REPLACE FUNCTION ingestion.classify(p_run_id bigint) RETURNS void
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE
    r record;
    v_source text;
    v_errors jsonb;
    v_doc_id text;
    v_pub_id text;
    v_pub_status text;
    v_diff jsonb;
    v_unit text;
BEGIN
    SELECT data_source_id INTO v_source FROM ingestion.import_run WHERE id = p_run_id;
    FOR r IN SELECT * FROM ingestion.staged_record WHERE run_id = p_run_id ORDER BY id LOOP
        v_errors := r.errors;
        IF r.errors = '[]'::jsonb THEN
            IF NOT EXISTS (SELECT 1 FROM public.gwp_indicator WHERE code = r.gwp_indicator) THEN
                v_errors := v_errors || to_jsonb('unknown GWP indicator ' || r.gwp_indicator);
            END IF;
            IF NOT EXISTS (SELECT 1 FROM public.geography WHERE code = r.coefficient ->> 'geography_code') THEN
                v_errors := v_errors || to_jsonb('unknown geography ' || coalesce(r.coefficient ->> 'geography_code', 'NULL'));
            END IF;
            IF EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(r.coefficient -> 'modules', '[]'::jsonb)) m
                       WHERE m NOT IN (SELECT code FROM public.lifecycle_module))
               OR jsonb_array_length(coalesce(r.coefficient -> 'modules', '[]'::jsonb)) = 0 THEN
                v_errors := v_errors || to_jsonb('unknown or missing life-cycle modules'::text);
            END IF;
            IF r.material_id IS NOT NULL THEN
                SELECT functional_unit INTO v_unit FROM public.material WHERE id = r.material_id;
                IF NOT FOUND THEN
                    v_errors := v_errors || to_jsonb('unknown material ' || r.material_id);
                ELSIF v_unit <> r.coefficient ->> 'unit' THEN
                    v_errors := v_errors || to_jsonb(format('unit %s does not match the functional unit %s of %s',
                                                            r.coefficient ->> 'unit', v_unit, r.material_id));
                END IF;
            END IF;
        END IF;

        v_doc_id := NULL; v_pub_id := NULL; v_pub_status := NULL; v_diff := NULL;
        IF v_errors = '[]'::jsonb AND r.material_id IS NOT NULL AND r.excluded_reason IS NULL THEN
            SELECT id INTO v_doc_id FROM public.source_document
            WHERE data_source_id = v_source AND external_id = r.external_id AND version = r.version;
            IF v_doc_id IS NOT NULL THEN
                SELECT f.id, f.status INTO v_pub_id, v_pub_status
                FROM ingestion.published_for(v_doc_id, r.source_record_id, r.gwp_indicator) f;
            END IF;
            IF v_pub_id IS NOT NULL THEN
                v_diff := ingestion.coefficient_diff(r.coefficient, r.material_id, r.product ->> 'name', v_pub_id);
            END IF;
        END IF;

        UPDATE ingestion.staged_record SET
            errors = v_errors,
            change = CASE WHEN v_errors <> '[]'::jsonb OR r.excluded_reason IS NOT NULL THEN 'rejected'
                          WHEN r.material_id IS NULL THEN 'unmatched'
                          WHEN v_pub_id IS NULL THEN 'new'
                          WHEN v_pub_status <> 'active' THEN 'retired'
                          WHEN v_diff = '{}'::jsonb THEN 'unchanged'
                          ELSE 'changed' END,
            changed_fields = NULLIF(v_diff, '{}'::jsonb),
            published_coefficient_id = v_pub_id
        WHERE id = r.id;
    END LOOP;

    UPDATE ingestion.import_run SET counts = (
        SELECT jsonb_build_object(
            'files', (SELECT count(*) FROM ingestion.retrieved_file WHERE run_id = p_run_id),
            'files_unchanged', (SELECT count(*) FROM ingestion.retrieved_file WHERE run_id = p_run_id AND unchanged),
            'records', count(*),
            'new', count(*) FILTER (WHERE change = 'new'),
            'changed', count(*) FILTER (WHERE change = 'changed'),
            'unchanged', count(*) FILTER (WHERE change = 'unchanged'),
            'unmatched', count(*) FILTER (WHERE change = 'unmatched'),
            'rejected', count(*) FILTER (WHERE change = 'rejected'),
            'excluded', count(*) FILTER (WHERE excluded_reason IS NOT NULL),
            'retired', count(*) FILTER (WHERE change = 'retired'),
            'requires_review', count(*) FILTER (WHERE requires_review AND change IN ('new', 'changed')),
            'ignored', coalesce((SELECT (counts ->> 'ignored')::int FROM ingestion.import_run WHERE id = p_run_id), 0))
        FROM ingestion.staged_record WHERE run_id = p_run_id)
    WHERE id = p_run_id;
END
$$;

CREATE OR REPLACE FUNCTION ingestion.summary(p_run_id bigint) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
    SELECT jsonb_build_object(
        'run', to_jsonb(r) - 'options',
        'records', coalesce((
            SELECT jsonb_agg(jsonb_build_object(
                       'id', s.id, 'change', s.change, 'key', s.external_id || ' ' || s.version || ' | '
                                  || s.source_record_id || ' | ' || s.gwp_indicator,
                       'name', s.record_name, 'material_id', s.material_id, 'match_method', s.match_method,
                       'value', (s.coefficient ->> 'declared_value') || ' ' || (s.coefficient ->> 'declared_value_unit')
                                || ' per ' || (s.coefficient ->> 'declared_quantity') || ' ' || (s.coefficient ->> 'declared_unit'),
                       'gwp_value', s.coefficient -> 'gwp_value', 'unit', s.coefficient ->> 'unit',
                       'extraction_method', s.extraction_method, 'requires_review', s.requires_review,
                       'changed_fields', s.changed_fields, 'errors', s.errors,
                       'excluded_reason', s.excluded_reason, 'published_coefficient_id', s.published_coefficient_id)
                   ORDER BY CASE s.change WHEN 'rejected' THEN 1 WHEN 'unmatched' THEN 2 WHEN 'changed' THEN 3
                                          WHEN 'new' THEN 4 WHEN 'retired' THEN 5 ELSE 6 END, s.id)
            FROM ingestion.staged_record s WHERE s.run_id = r.id), '[]'::jsonb))
    FROM ingestion.import_run r WHERE r.id = p_run_id
$$;

-- -----------------------------------------------------------------------------
-- Review actions on staged runs (all logged)
-- -----------------------------------------------------------------------------
CREATE FUNCTION ingestion.awaiting_review(p_run_id bigint) RETURNS ingestion.import_run
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_run ingestion.import_run;
BEGIN
    SELECT * INTO v_run FROM ingestion.import_run WHERE id = p_run_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'run % not found', p_run_id USING ERRCODE = 'no_data_found'; END IF;
    IF v_run.outcome NOT IN ('staged', 'no_changes') THEN
        RAISE EXCEPTION 'run % is %: only a run awaiting review can change', p_run_id, v_run.outcome;
    END IF;
    RETURN v_run;
END
$$;

CREATE OR REPLACE FUNCTION ingestion.set_material(p_record_id bigint, p_material_id text, p_by text) RETURNS jsonb
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_run bigint; v_old text;
BEGIN
    SELECT run_id, material_id INTO v_run, v_old FROM ingestion.staged_record WHERE id = p_record_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'staged record % not found', p_record_id USING ERRCODE = 'no_data_found'; END IF;
    PERFORM ingestion.awaiting_review(v_run);
    IF NOT EXISTS (SELECT 1 FROM public.material WHERE id = p_material_id) THEN
        RAISE EXCEPTION 'unknown material % (materials are never created by a review)', p_material_id;
    END IF;
    UPDATE ingestion.staged_record SET
        material_id = p_material_id,
        match_method = 'manual: ' || p_by,
        coefficient = coefficient || jsonb_build_object('material_id', p_material_id),
        product = CASE WHEN product IS NULL THEN NULL ELSE product || jsonb_build_object('material_id', p_material_id) END
    WHERE id = p_record_id;
    PERFORM admin.set_context(p_by, NULL, NULL, v_run);
    PERFORM admin.log('staged_record', p_record_id::text, 'material matched', NULL, p_material_id,
                      jsonb_build_object('previous_material_id', v_old));
    PERFORM admin.clear_context();
    PERFORM ingestion.classify(v_run);
    UPDATE ingestion.import_run SET outcome = 'staged' WHERE id = v_run AND outcome = 'no_changes'
        AND (counts ->> 'new')::int + (counts ->> 'changed')::int > 0;
    RETURN ingestion.summary(v_run);
END
$$;

-- Leave one record of a run out of its publication, with a reason.
CREATE FUNCTION ingestion.exclude_record(p_record_id bigint, p_by text, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_run bigint;
BEGIN
    IF coalesce(btrim(p_reason), '') = '' THEN RAISE EXCEPTION 'give a reason for excluding the record'; END IF;
    SELECT run_id INTO v_run FROM ingestion.staged_record WHERE id = p_record_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'staged record % not found', p_record_id USING ERRCODE = 'no_data_found'; END IF;
    PERFORM ingestion.awaiting_review(v_run);
    UPDATE ingestion.staged_record SET excluded_by = p_by, excluded_reason = p_reason WHERE id = p_record_id;
    PERFORM admin.set_context(p_by, NULL, NULL, v_run);
    PERFORM admin.log('staged_record', p_record_id::text, 'record excluded', p_reason);
    PERFORM admin.clear_context();
    PERFORM ingestion.classify(v_run);
    RETURN ingestion.summary(v_run);
END
$$;

CREATE OR REPLACE FUNCTION ingestion.reject(p_run_id bigint, p_by text, p_note text) RETURNS jsonb
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
    PERFORM ingestion.awaiting_review(p_run_id);
    UPDATE ingestion.import_run SET outcome = 'rejected', reviewed_by = p_by, reviewed_at = now(), review_note = p_note
    WHERE id = p_run_id;
    PERFORM admin.set_context(p_by, NULL, NULL, p_run_id);
    PERFORM admin.log('run', p_run_id::text, 'run rejected', p_note);
    PERFORM admin.clear_context();
    RETURN ingestion.summary(p_run_id);
END
$$;

-- Publish a run: new records are inserted; a changed record becomes a new
-- coefficient that supersedes the published one; a new document version
-- supersedes the earlier versions of its series. One transaction; logged.
CREATE OR REPLACE FUNCTION ingestion.approve(p_run_id bigint, p_by text, p_note text DEFAULT NULL,
                                             p_reviewed boolean DEFAULT false) RETURNS jsonb
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE
    v_run ingestion.import_run;
    r ingestion.staged_record;
    v_mfr text;
    v_prd text;
    v_prd_material text;
    v_doc text;
    v_new_docs text[] := '{}';
    v_coef jsonb;
    v_id text;
    v_published int := 0;
    v_corrected int := 0;
    v_superseded int := 0;
    v_file text;
    n int;
    d record;
BEGIN
    IF p_by IS NULL OR btrim(p_by) = '' THEN
        RAISE EXCEPTION 'name the reviewer who approves the run';
    END IF;
    v_run := ingestion.awaiting_review(p_run_id);

    -- the published data may have changed since the run was staged
    PERFORM ingestion.classify(p_run_id);

    IF NOT p_reviewed AND EXISTS (SELECT 1 FROM ingestion.staged_record WHERE run_id = p_run_id
                                  AND requires_review AND change IN ('new', 'changed')) THEN
        RAISE EXCEPTION 'run % has values that need review (extracted from PDFs or entered by hand): check each against its source, then approve with the review confirmed', p_run_id;
    END IF;

    PERFORM admin.set_context(p_by, 'imported', p_note, p_run_id);

    FOR r IN SELECT * FROM ingestion.staged_record WHERE run_id = p_run_id AND change IN ('new', 'changed') ORDER BY id LOOP
        PERFORM set_config('registry.action', 'imported', true);
        PERFORM set_config('registry.related_id', '', true);
        -- manufacturer: natural key (name, country)
        v_mfr := NULL;
        IF r.manufacturer IS NOT NULL THEN
            SELECT id INTO v_mfr FROM public.manufacturer
            WHERE name = r.manufacturer ->> 'name' AND country_code = coalesce(r.manufacturer ->> 'country_code', 'AU');
            IF v_mfr IS NULL THEN
                INSERT INTO public.manufacturer (id, name, abn, country_code, website)
                SELECT id, name, abn, coalesce(country_code, 'AU'), website
                FROM jsonb_populate_record(NULL::public.manufacturer, r.manufacturer)
                RETURNING id INTO v_mfr;
            END IF;
        END IF;

        -- product: natural key (manufacturer, name); its material must agree
        v_prd := NULL;
        IF r.product IS NOT NULL THEN
            IF v_mfr IS NULL THEN RAISE EXCEPTION 'record %: a product needs a manufacturer', r.id; END IF;
            SELECT id, material_id INTO v_prd, v_prd_material FROM public.product
            WHERE manufacturer_id = v_mfr AND name = r.product ->> 'name';
            IF v_prd IS NULL THEN
                INSERT INTO public.product (id, material_id, manufacturer_id, name, product_code, description)
                SELECT id, r.material_id, v_mfr, name, product_code, description
                FROM jsonb_populate_record(NULL::public.product, r.product)
                RETURNING id INTO v_prd;
            ELSIF v_prd_material <> r.material_id THEN
                RAISE EXCEPTION 'record %: product % is published under material %, not %',
                    r.id, v_prd, v_prd_material, r.material_id;
            END IF;
        END IF;

        -- document: natural key (data source, external id, version)
        SELECT id INTO v_doc FROM public.source_document
        WHERE data_source_id = v_run.data_source_id AND external_id = r.external_id AND version = r.version;
        IF v_doc IS NULL THEN
            INSERT INTO public.source_document (id, data_source_id, external_id, title, version, standard, pcr,
                third_party_verified, publication_date, valid_from, valid_until, url, retrieved_at, source_attributes, notes)
            SELECT id, v_run.data_source_id, r.external_id, title, r.version, standard, pcr,
                   coalesce(third_party_verified, false), publication_date, valid_from, valid_until, url, retrieved_at,
                   coalesce(source_attributes, '{}'::jsonb), notes
            FROM jsonb_populate_record(NULL::public.source_document, r.document)
            RETURNING id INTO v_doc;
            v_new_docs := v_new_docs || v_doc;
        END IF;

        -- a changed value: the published coefficient is superseded, never overwritten
        IF r.change = 'changed' THEN
            UPDATE public.carbon_coefficient
            SET status = 'superseded', superseded_by = r.coefficient ->> 'id',
                status_reason = format('Value changed in the source; re-imported by run %s', p_run_id)
            WHERE id = r.published_coefficient_id;
            v_corrected := v_corrected + 1;
            PERFORM set_config('registry.action', 'corrected (re-import)', true);
            PERFORM set_config('registry.related_id', r.published_coefficient_id, true);
        END IF;

        v_coef := r.coefficient || jsonb_build_object('material_id', r.material_id, 'product_id', v_prd,
                                                      'source_document_id', v_doc, 'status', 'active',
                                                      'source_record_id', r.source_record_id,
                                                      'gwp_indicator', r.gwp_indicator);
        INSERT INTO public.carbon_coefficient (id, material_id, product_id, source_document_id, source_record_id,
            source_record_name, source_url, geography_code, gwp_indicator, characterisation_method, system_boundary,
            data_specificity, declared_value, declared_value_unit, declared_quantity, declared_unit, gwp_value, unit,
            normalisation_factor, normalisation_note, status, source_attributes)
        SELECT id, material_id, product_id, source_document_id, source_record_id, source_record_name, source_url,
               geography_code, gwp_indicator, characterisation_method, system_boundary, data_specificity,
               declared_value, coalesce(declared_value_unit, 'kgCO2e'), declared_quantity, declared_unit, gwp_value,
               unit, coalesce(normalisation_factor, 1), normalisation_note, status,
               coalesce(source_attributes, '{}'::jsonb)
        FROM jsonb_populate_record(NULL::public.carbon_coefficient, v_coef)
        RETURNING id INTO v_id;
        INSERT INTO public.carbon_coefficient_module (coefficient_id, module_code)
        SELECT v_id, m FROM jsonb_array_elements_text(r.coefficient -> 'modules') m;

        -- the registry's check: values from PDFs or manual entries were checked one by one;
        -- structured imports were approved as a run
        SELECT location || ' (SHA-256 ' || left(sha256, 16) || '…)' INTO v_file FROM ingestion.retrieved_file WHERE id = r.file_id;
        INSERT INTO public.coefficient_verification (coefficient_id, transcribed_by, transcribed_on, checked_by,
                                                     checked_on, checked_against, result, notes)
        VALUES (v_id, format('ingestion connector %s %s (%s)', v_run.connector, v_run.connector_version, r.extraction_method),
                current_date, admin.display_name(p_by), current_date,
                coalesce(v_file, 'run ' || p_run_id) || ', ' || r.source_record_id,
                CASE WHEN r.requires_review AND p_reviewed THEN 'match' ELSE 'approved' END,
                format('Run %s. %s', p_run_id,
                       CASE WHEN r.requires_review AND p_reviewed THEN 'Values checked against the source before approval.'
                            ELSE 'Automated extraction; approved as part of the run, not checked value by value.' END));

        UPDATE ingestion.staged_record SET published_coefficient_id = v_id WHERE id = r.id;
        v_published := v_published + 1;
    END LOOP;

    -- a new version supersedes the earlier versions of the same document series
    PERFORM set_config('registry.related_id', '', true);
    FOR d IN SELECT * FROM public.source_document WHERE id = ANY (v_new_docs) LOOP
        UPDATE public.carbon_coefficient c
        SET status = 'superseded',
            superseded_by = (SELECT n.id FROM public.carbon_coefficient n
                             WHERE n.source_document_id = d.id AND n.status = 'active'
                               AND n.source_record_id = c.source_record_id AND n.gwp_indicator = c.gwp_indicator
                             LIMIT 1),
            status_reason = format('Superseded by %s version %s (run %s)', d.external_id, d.version, p_run_id)
        FROM public.source_document o
        WHERE c.source_document_id = o.id AND c.status = 'active'
          AND o.data_source_id = d.data_source_id AND o.id <> d.id AND o.version <> d.version
          AND ingestion.document_series(o.external_id, o.source_attributes)
              = ingestion.document_series(d.external_id, d.source_attributes)
          AND (o.publication_date IS NULL OR d.publication_date IS NULL OR o.publication_date <= d.publication_date);
        GET DIAGNOSTICS n = ROW_COUNT;
        v_superseded := v_superseded + n;
    END LOOP;

    UPDATE ingestion.import_run SET outcome = 'approved', reviewed_by = p_by, reviewed_at = now(), review_note = p_note,
        counts = counts || jsonb_build_object('published', v_published, 'corrected', v_corrected,
                                              'superseded', v_superseded, 'documents_added', cardinality(v_new_docs))
    WHERE id = p_run_id;
    PERFORM admin.log('run', p_run_id::text, 'run approved', p_note, NULL,
                      jsonb_build_object('published', v_published, 'corrected', v_corrected, 'superseded', v_superseded,
                                         'documents_added', cardinality(v_new_docs), 'values_reviewed', p_reviewed));
    PERFORM admin.clear_context();
    RETURN ingestion.summary(p_run_id);
END
$$;

-- -----------------------------------------------------------------------------
-- Corrections, withdrawals and document metadata (all logged)
-- -----------------------------------------------------------------------------

-- Fields a correction may change. The natural key (document, source record,
-- indicator) stays; gwp_value is recomputed by the normalisation rule; the new
-- coefficient gets a new UUIDv7.
CREATE FUNCTION admin.correctable_fields() RETURNS text[]
LANGUAGE sql IMMUTABLE AS $$
    SELECT ARRAY['material_id', 'product_id', 'source_record_name', 'source_url', 'geography_code',
                 'characterisation_method', 'system_boundary', 'data_specificity', 'declared_value',
                 'declared_value_unit', 'declared_quantity', 'declared_unit', 'unit', 'normalisation_factor',
                 'normalisation_note', 'source_attributes', 'modules']
$$;

CREATE FUNCTION admin.correct_coefficient(p_coefficient_id text, p_changes jsonb, p_reason text, p_actor text)
RETURNS text
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE
    v_old public.carbon_coefficient;
    v_new public.carbon_coefficient;
    v_bad text[];
    v_modules text[];
BEGIN
    IF coalesce(btrim(p_reason), '') = '' THEN RAISE EXCEPTION 'give a reason for the correction'; END IF;
    IF p_changes IS NULL OR jsonb_typeof(p_changes) <> 'object' OR p_changes = '{}'::jsonb THEN
        RAISE EXCEPTION 'give the corrected fields as a JSON object';
    END IF;
    SELECT array_agg(k) INTO v_bad FROM jsonb_object_keys(p_changes) k WHERE k <> ALL (admin.correctable_fields());
    IF v_bad IS NOT NULL THEN
        RAISE EXCEPTION 'these fields cannot be corrected: % (correctable: %)', v_bad, admin.correctable_fields();
    END IF;
    SELECT * INTO v_old FROM public.carbon_coefficient WHERE id = p_coefficient_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'coefficient % not found', p_coefficient_id USING ERRCODE = 'no_data_found'; END IF;
    IF v_old.status <> 'active' THEN
        RAISE EXCEPTION 'coefficient % is %: correct its active successor %', p_coefficient_id, v_old.status,
            coalesce(v_old.superseded_by, '(none)');
    END IF;

    v_new := jsonb_populate_record(v_old, p_changes - 'modules');
    v_new.id := admin.uuid7();
    v_new.status := 'active';
    v_new.superseded_by := NULL;
    v_new.status_reason := NULL;
    v_new.status_changed_at := NULL;
    v_new.created_at := now();
    v_new.updated_at := now();
    v_new.gwp_value := trim_scale(v_new.declared_value * CASE v_new.declared_value_unit WHEN 'tCO2e' THEN 1000 ELSE 1 END
                                  / v_new.declared_quantity * v_new.normalisation_factor);

    PERFORM admin.set_context(p_actor, 'corrected', p_reason, NULL, p_coefficient_id);
    UPDATE public.carbon_coefficient SET status = 'superseded', superseded_by = v_new.id, status_reason = p_reason
    WHERE id = p_coefficient_id;
    INSERT INTO public.carbon_coefficient SELECT v_new.*;

    IF p_changes ? 'modules' THEN
        SELECT array_agg(m) INTO v_modules FROM jsonb_array_elements_text(p_changes -> 'modules') m;
    ELSE
        SELECT array_agg(module_code) INTO v_modules FROM public.carbon_coefficient_module WHERE coefficient_id = p_coefficient_id;
    END IF;
    INSERT INTO public.carbon_coefficient_module (coefficient_id, module_code) SELECT v_new.id, unnest(v_modules);

    -- the corrected record has been entered, not yet checked by a second person
    INSERT INTO public.coefficient_verification (coefficient_id, transcribed_by, transcribed_on, notes)
    VALUES (v_new.id, admin.display_name(p_actor) || ' (correction of ' || p_coefficient_id || ')', current_date,
            'Correction: ' || p_reason);
    PERFORM admin.clear_context();
    RETURN v_new.id;
END
$$;

CREATE FUNCTION admin.withdraw_coefficient(p_coefficient_id text, p_reason text, p_actor text) RETURNS void
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_status text;
BEGIN
    IF coalesce(btrim(p_reason), '') = '' THEN RAISE EXCEPTION 'give a reason for the withdrawal'; END IF;
    SELECT status INTO v_status FROM public.carbon_coefficient WHERE id = p_coefficient_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'coefficient % not found', p_coefficient_id USING ERRCODE = 'no_data_found'; END IF;
    IF v_status = 'withdrawn' THEN RAISE EXCEPTION 'coefficient % is already withdrawn', p_coefficient_id; END IF;
    PERFORM admin.set_context(p_actor, NULL, p_reason);
    UPDATE public.carbon_coefficient SET status = 'withdrawn', status_reason = p_reason WHERE id = p_coefficient_id;
    PERFORM admin.clear_context();
END
$$;

-- Withdraw every active coefficient of a document (e.g. a withdrawn EPD).
CREATE FUNCTION admin.withdraw_document(p_document_id text, p_reason text, p_actor text) RETURNS integer
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE n integer;
BEGIN
    IF coalesce(btrim(p_reason), '') = '' THEN RAISE EXCEPTION 'give a reason for the withdrawal'; END IF;
    IF NOT EXISTS (SELECT 1 FROM public.source_document WHERE id = p_document_id) THEN
        RAISE EXCEPTION 'document % not found', p_document_id USING ERRCODE = 'no_data_found';
    END IF;
    PERFORM admin.set_context(p_actor, NULL, p_reason);
    UPDATE public.carbon_coefficient SET status = 'withdrawn', status_reason = p_reason
    WHERE source_document_id = p_document_id AND status = 'active';
    GET DIAGNOSTICS n = ROW_COUNT;
    PERFORM admin.log('document', p_document_id, 'withdrawn', p_reason, NULL, jsonb_build_object('coefficients_withdrawn', n));
    PERFORM admin.clear_context();
    RETURN n;
END
$$;

-- Correct a document's metadata (not its identity); the old and new values are logged.
CREATE FUNCTION admin.update_document(p_document_id text, p_changes jsonb, p_reason text, p_actor text) RETURNS void
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE
    v_allowed constant text[] := ARRAY['title', 'standard', 'pcr', 'third_party_verified', 'publication_date',
                                       'valid_from', 'valid_until', 'url', 'notes'];
    v_bad text[];
    v_doc public.source_document;
BEGIN
    IF coalesce(btrim(p_reason), '') = '' THEN RAISE EXCEPTION 'give a reason for the change'; END IF;
    SELECT array_agg(k) INTO v_bad FROM jsonb_object_keys(coalesce(p_changes, '{}'::jsonb)) k WHERE k <> ALL (v_allowed);
    IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'these document fields cannot be changed: % (allowed: %)', v_bad, v_allowed; END IF;
    SELECT * INTO v_doc FROM public.source_document WHERE id = p_document_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'document % not found', p_document_id USING ERRCODE = 'no_data_found'; END IF;
    v_doc := jsonb_populate_record(v_doc, p_changes);
    PERFORM admin.set_context(p_actor, NULL, p_reason);
    UPDATE public.source_document SET title = v_doc.title, standard = v_doc.standard, pcr = v_doc.pcr,
        third_party_verified = v_doc.third_party_verified, publication_date = v_doc.publication_date,
        valid_from = v_doc.valid_from, valid_until = v_doc.valid_until, url = v_doc.url, notes = v_doc.notes
    WHERE id = p_document_id;
    PERFORM admin.clear_context();
END
$$;

-- Record the registry's check of a record (a second person confirming it).
CREATE FUNCTION admin.verify_coefficient(p_coefficient_id text, p_checked_against text, p_notes text, p_actor text)
RETURNS void
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_by text := admin.display_name(p_actor); v_transcribed text;
BEGIN
    IF coalesce(btrim(p_checked_against), '') = '' THEN RAISE EXCEPTION 'say what the record was checked against'; END IF;
    IF NOT EXISTS (SELECT 1 FROM public.carbon_coefficient WHERE id = p_coefficient_id) THEN
        RAISE EXCEPTION 'coefficient % not found', p_coefficient_id USING ERRCODE = 'no_data_found';
    END IF;
    SELECT transcribed_by INTO v_transcribed FROM public.coefficient_verification WHERE coefficient_id = p_coefficient_id;
    IF v_transcribed IS NOT NULL AND v_transcribed LIKE v_by || ' (correction%' THEN
        RAISE EXCEPTION 'a correction is checked by someone other than the maintainer who made it';
    END IF;
    INSERT INTO public.coefficient_verification AS v (coefficient_id, transcribed_by, transcribed_on, checked_by,
                                                      checked_on, checked_against, result, notes)
    VALUES (p_coefficient_id, 'unknown (recorded before the registry check)', current_date, v_by, current_date,
            p_checked_against, 'match', p_notes)
    ON CONFLICT (coefficient_id) DO UPDATE SET checked_by = excluded.checked_by, checked_on = excluded.checked_on,
        checked_against = excluded.checked_against, result = 'match',
        notes = concat_ws(' ', v.notes, excluded.notes);
    PERFORM admin.set_context(p_actor, NULL, NULL);
    PERFORM admin.log('coefficient', p_coefficient_id, 'verified', p_notes, NULL,
                      jsonb_build_object('checked_against', p_checked_against));
    PERFORM admin.clear_context();
END
$$;

CREATE FUNCTION admin.set_classification(p_material_id text, p_scheme text, p_scheme_version text, p_code text,
                                         p_title text, p_reason text, p_actor text) RETURNS void
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
    INSERT INTO public.material_classification (material_id, scheme, scheme_version, code, title)
    VALUES (p_material_id, p_scheme, p_scheme_version, p_code, p_title)
    ON CONFLICT (material_id, scheme, code) DO UPDATE SET scheme_version = excluded.scheme_version, title = excluded.title;
    PERFORM admin.set_context(p_actor, NULL, NULL);
    PERFORM admin.log('material', p_material_id, 'classification set', p_reason, NULL,
                      jsonb_build_object('scheme', p_scheme, 'scheme_version', p_scheme_version, 'code', p_code, 'title', p_title));
    PERFORM admin.clear_context();
END
$$;

CREATE FUNCTION admin.remove_classification(p_material_id text, p_scheme text, p_code text, p_reason text, p_actor text)
RETURNS void
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
    DELETE FROM public.material_classification WHERE material_id = p_material_id AND scheme = p_scheme AND code = p_code;
    IF NOT FOUND THEN RAISE EXCEPTION 'no % code % for %', p_scheme, p_code, p_material_id USING ERRCODE = 'no_data_found'; END IF;
    PERFORM admin.set_context(p_actor, NULL, NULL);
    PERFORM admin.log('material', p_material_id, 'classification removed', p_reason, NULL,
                      jsonb_build_object('scheme', p_scheme, 'code', p_code));
    PERFORM admin.clear_context();
END
$$;

-- -----------------------------------------------------------------------------
-- Monitoring
-- -----------------------------------------------------------------------------
CREATE VIEW admin.import_status AS
SELECT ds.id AS data_source_id, ds.name, ds.redistribution,
       (SELECT max(r.started_at) FROM ingestion.import_run r WHERE r.data_source_id = ds.id) AS last_run_at,
       (SELECT max(r.started_at) FROM ingestion.import_run r
        WHERE r.data_source_id = ds.id AND r.outcome IN ('staged', 'no_changes', 'approved')) AS last_successful_run_at,
       (SELECT max(r.reviewed_at) FROM ingestion.import_run r
        WHERE r.data_source_id = ds.id AND r.outcome = 'approved') AS last_approved_at,
       (SELECT max(r.started_at) FROM ingestion.import_run r
        WHERE r.data_source_id = ds.id AND r.outcome = 'failed') AS last_failed_at,
       (SELECT count(*) FROM ingestion.import_run r
        WHERE r.data_source_id = ds.id AND r.outcome = 'staged') AS runs_awaiting_review,
       (SELECT count(*) FROM public.carbon_coefficient c JOIN public.source_document d ON d.id = c.source_document_id
        WHERE d.data_source_id = ds.id AND c.status = 'active') AS active_datasets
FROM public.data_source ds;
COMMENT ON VIEW admin.import_status IS 'Per data source: last run, last successful run, last approval, last failure, runs awaiting review.';

CREATE VIEW admin.failed_runs AS
SELECT r.id AS run_id, r.data_source_id, r.connector, r.started_at, r.error
FROM ingestion.import_run r
WHERE r.outcome = 'failed'
  -- a failure is resolved once a later run of the same source succeeds
  AND NOT EXISTS (SELECT 1 FROM ingestion.import_run l
                  WHERE l.data_source_id = r.data_source_id AND l.id > r.id
                    AND l.outcome IN ('staged', 'no_changes', 'approved'));
COMMENT ON VIEW admin.failed_runs IS 'Failed runs not yet followed by a successful run of the same source.';

CREATE VIEW admin.pending_reviews AS
SELECT r.id AS run_id, r.data_source_id, r.connector, r.started_at, r.counts,
       (SELECT count(*) FROM ingestion.staged_record s WHERE s.run_id = r.id AND s.change = 'unmatched') AS unmatched
FROM ingestion.import_run r
WHERE r.outcome = 'staged';
COMMENT ON VIEW admin.pending_reviews IS 'Staged runs waiting for a maintainer to approve or reject them.';

-- Documents with active datasets that have expired or expire within p_days.
CREATE FUNCTION admin.document_expiry(p_days integer DEFAULT 90, p_on date DEFAULT current_date)
RETURNS TABLE (document_id text, data_source_id text, external_id text, version text, title text,
               valid_until date, days_left integer, active_datasets bigint, state text)
LANGUAGE sql STABLE SET search_path = '' AS $$
    SELECT d.id, d.data_source_id, d.external_id, d.version, d.title, d.valid_until,
           d.valid_until - p_on, count(c.id),
           CASE WHEN d.valid_until < p_on THEN 'expired' ELSE 'expiring' END
    FROM public.source_document d
    JOIN public.carbon_coefficient c ON c.source_document_id = d.id AND c.status = 'active'
    WHERE d.valid_until IS NOT NULL AND d.valid_until <= p_on + p_days
    GROUP BY d.id
    ORDER BY d.valid_until, d.id
$$;

-- -----------------------------------------------------------------------------
-- Data quality
-- -----------------------------------------------------------------------------
-- One row per issue. Checks:
--   missing_url, missing_publication_date, missing_validity, missing_standard,
--   missing_pcr (EPD and PCF documents, which are expected to state them);
--   expired_active (an expired document with active datasets); outlier (an
--   active value more than 3 times above or below the median of the active
--   datasets for the same material, unit, indicator and modules, where there
--   are at least 3); unverified (no registry check recorded).
CREATE VIEW admin.quality_issues AS
WITH docs AS (
    SELECT d.*, ds.source_type,
           EXISTS (SELECT 1 FROM public.carbon_coefficient c WHERE c.source_document_id = d.id AND c.status = 'active') AS in_use
    FROM public.source_document d JOIN public.data_source ds ON ds.id = d.data_source_id
),
active AS (
    SELECT c.*, (SELECT string_agg(m.module_code, ',' ORDER BY m.module_code)
                 FROM public.carbon_coefficient_module m WHERE m.coefficient_id = c.id) AS modules
    FROM public.carbon_coefficient c WHERE c.status = 'active'
),
groups AS (
    SELECT material_id, unit, gwp_indicator, modules, count(*) AS n,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY gwp_value) AS median
    FROM active GROUP BY material_id, unit, gwp_indicator, modules
)
SELECT 'missing_url' AS check_name, 'document' AS entity_type, d.id AS entity_id, NULL::text AS material_id,
       format('%s %s has no URL', d.external_id, d.version) AS detail
FROM docs d WHERE d.in_use AND d.url IS NULL
UNION ALL
SELECT 'missing_publication_date', 'document', d.id, NULL, format('%s %s has no publication date', d.external_id, d.version)
FROM docs d WHERE d.in_use AND d.publication_date IS NULL AND d.source_type IN ('EPD', 'PCF')
UNION ALL
SELECT 'missing_validity', 'document', d.id, NULL, format('%s %s has no validity end date', d.external_id, d.version)
FROM docs d WHERE d.in_use AND d.valid_until IS NULL AND d.source_type IN ('EPD', 'PCF')
UNION ALL
SELECT 'missing_standard', 'document', d.id, NULL, format('%s %s states no standard', d.external_id, d.version)
FROM docs d WHERE d.in_use AND d.standard IS NULL AND d.source_type IN ('EPD', 'PCF')
UNION ALL
SELECT 'missing_pcr', 'document', d.id, NULL, format('%s %s states no PCR', d.external_id, d.version)
FROM docs d WHERE d.in_use AND d.pcr IS NULL AND d.source_type IN ('EPD', 'PCF')
UNION ALL
SELECT 'expired_active', 'document', d.id, NULL,
       format('%s %s expired on %s and still has active datasets', d.external_id, d.version, d.valid_until)
FROM docs d WHERE d.in_use AND d.valid_until < current_date
UNION ALL
SELECT 'outlier', 'coefficient', a.id, a.material_id,
       format('%s %s/%s (%s, %s) is %sx the median %s of %s datasets', a.gwp_value, 'kgCO2e', a.unit, a.gwp_indicator,
              a.modules, round((a.gwp_value / g.median)::numeric, 1), round(g.median::numeric, 4), g.n)
FROM active a JOIN groups g USING (material_id, unit, gwp_indicator, modules)
WHERE g.n >= 3 AND g.median > 0 AND (a.gwp_value > 3 * g.median OR a.gwp_value < g.median / 3)
UNION ALL
SELECT 'unverified', 'coefficient', a.id, a.material_id,
       CASE WHEN v.coefficient_id IS NULL THEN 'no registry check recorded'
            ELSE 'entered by ' || v.transcribed_by || ', not yet checked' END
FROM active a LEFT JOIN public.coefficient_verification v ON v.coefficient_id = a.id
WHERE v.checked_by IS NULL;
COMMENT ON VIEW admin.quality_issues IS 'Data-quality issues: missing metadata, expired documents in use, outliers, records without a registry check.';

-- Everything a maintainer needs to know, in one JSON document (admin page,
-- python -m ingestion monitor, the scheduled GitHub issue).
CREATE FUNCTION admin.monitoring_report(p_days integer DEFAULT 90) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
    SELECT jsonb_build_object(
        'generated_at', now(),
        'expiry_window_days', p_days,
        'import_status', (SELECT coalesce(jsonb_agg(to_jsonb(s) ORDER BY s.data_source_id), '[]') FROM admin.import_status s),
        'failed_runs', (SELECT coalesce(jsonb_agg(to_jsonb(f) ORDER BY f.started_at DESC), '[]') FROM admin.failed_runs f),
        'pending_reviews', (SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY p.started_at), '[]') FROM admin.pending_reviews p),
        'documents_expiring', (SELECT coalesce(jsonb_agg(to_jsonb(e)), '[]') FROM admin.document_expiry(p_days) e),
        'quality_counts', (SELECT coalesce(jsonb_object_agg(check_name, n), '{}')
                           FROM (SELECT check_name, count(*) AS n FROM admin.quality_issues GROUP BY check_name) q))
$$;

-- -----------------------------------------------------------------------------
-- admin_v1: the maintainer API (REST, Supabase Auth). Every function checks
-- that the caller is a signed-in maintainer and acts in their name.
-- -----------------------------------------------------------------------------
CREATE SCHEMA admin_v1;
COMMENT ON SCHEMA admin_v1 IS 'Maintainer API: review, approval, corrections and monitoring. Signed-in maintainers only.';

CREATE FUNCTION admin_v1.require_maintainer() RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_email text := admin.current_maintainer();
BEGIN
    IF v_email IS NULL THEN
        PERFORM api_internal.raise_http(403, 'forbidden', 'Maintainers only: sign in with an email on the maintainer list.');
    END IF;
    RETURN v_email;
END
$$;

-- Turns a workflow error into an HTTP 404 (not found) or 400 (refused) response.
CREATE FUNCTION admin_v1.fail(p_sqlstate text, p_message text) RETURNS void
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
    IF p_sqlstate = 'P0002' THEN
        PERFORM api_internal.raise_http(404, 'not_found', p_message);
    ELSE
        PERFORM api_internal.raise_http(400, 'rejected', p_message);
    END IF;
END
$$;

CREATE FUNCTION admin_v1.whoami() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
    SELECT jsonb_build_object('email', lower(admin.jwt_claims() ->> 'email'),
                              'is_maintainer', admin.current_maintainer() IS NOT NULL,
                              'name', (SELECT name FROM admin.maintainer WHERE email = admin.current_maintainer()))
$$;

CREATE FUNCTION admin_v1.overview(days integer DEFAULT 90) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
    PERFORM admin_v1.require_maintainer();
    RETURN admin.monitoring_report(days);
END
$$;

CREATE FUNCTION admin_v1.runs(outcome text DEFAULT NULL, max_rows integer DEFAULT 50) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
    PERFORM admin_v1.require_maintainer();
    RETURN (SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.id DESC), '[]') FROM (
        SELECT r.id, r.data_source_id, r.connector, r.connector_version, r.started_at, r.finished_at, r.outcome,
               r.counts, r.error, admin.display_name(r.reviewed_by) AS reviewed_by, r.reviewed_at, r.review_note
        FROM ingestion.import_run r
        WHERE runs.outcome IS NULL OR r.outcome = runs.outcome
        ORDER BY r.id DESC LIMIT least(coalesce(max_rows, 50), 500)) x);
END
$$;

CREATE FUNCTION admin_v1.run(run_id bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v jsonb;
BEGIN
    PERFORM admin_v1.require_maintainer();
    v := ingestion.summary(run_id);
    IF v IS NULL THEN PERFORM api_internal.raise_http(404, 'not_found', 'Unknown run: ' || run_id); END IF;
    RETURN v;
END
$$;

CREATE FUNCTION admin_v1.review_queue() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
    PERFORM admin_v1.require_maintainer();
    RETURN (SELECT coalesce(jsonb_agg(jsonb_build_object(
                'record_id', s.id, 'run_id', s.run_id, 'data_source_id', r.data_source_id, 'name', s.record_name,
                'key', s.source_record_id, 'gwp_indicator', s.gwp_indicator, 'unit', s.coefficient ->> 'unit',
                'value', s.coefficient -> 'gwp_value') ORDER BY s.id), '[]')
            FROM ingestion.staged_record s JOIN ingestion.import_run r ON r.id = s.run_id
            WHERE s.change = 'unmatched' AND r.outcome IN ('staged', 'no_changes'));
END
$$;

-- The write functions: each acts in the signed-in maintainer's name.
CREATE FUNCTION admin_v1.match_record(record_id bigint, material_id text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_by text := admin_v1.require_maintainer();
BEGIN
    RETURN ingestion.set_material(record_id, material_id, v_by);
EXCEPTION WHEN raise_exception OR no_data_found OR check_violation OR integrity_constraint_violation THEN
    PERFORM admin_v1.fail(SQLSTATE, SQLERRM); RETURN NULL;
END
$$;

CREATE FUNCTION admin_v1.exclude_record(record_id bigint, reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_by text := admin_v1.require_maintainer();
BEGIN
    RETURN ingestion.exclude_record(record_id, v_by, reason);
EXCEPTION WHEN raise_exception OR no_data_found OR check_violation OR integrity_constraint_violation THEN
    PERFORM admin_v1.fail(SQLSTATE, SQLERRM); RETURN NULL;
END
$$;

CREATE FUNCTION admin_v1.approve_run(run_id bigint, note text DEFAULT NULL, values_reviewed boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_by text := admin_v1.require_maintainer();
BEGIN
    RETURN ingestion.approve(run_id, v_by, note, values_reviewed);
EXCEPTION WHEN raise_exception OR no_data_found OR check_violation OR integrity_constraint_violation
          OR foreign_key_violation OR unique_violation OR not_null_violation THEN
    PERFORM admin_v1.fail(SQLSTATE, SQLERRM); RETURN NULL;
END
$$;

CREATE FUNCTION admin_v1.reject_run(run_id bigint, reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_by text := admin_v1.require_maintainer();
BEGIN
    IF coalesce(btrim(reason), '') = '' THEN PERFORM api_internal.raise_http(400, 'rejected', 'Give a reason for rejecting the run.'); END IF;
    RETURN ingestion.reject(run_id, v_by, reason);
EXCEPTION WHEN raise_exception OR no_data_found THEN
    PERFORM admin_v1.fail(SQLSTATE, SQLERRM); RETURN NULL;
END
$$;

CREATE FUNCTION admin_v1.correct_dataset(coefficient_id text, changes jsonb, reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_by text := admin_v1.require_maintainer(); v_id text;
BEGIN
    v_id := admin.correct_coefficient(coefficient_id, changes, reason, v_by);
    RETURN jsonb_build_object('corrected', coefficient_id, 'new_coefficient_id', v_id);
EXCEPTION WHEN raise_exception OR no_data_found OR check_violation OR integrity_constraint_violation
          OR foreign_key_violation OR unique_violation OR not_null_violation OR invalid_text_representation
          OR datatype_mismatch OR division_by_zero THEN
    PERFORM admin_v1.fail(SQLSTATE, SQLERRM); RETURN NULL;
END
$$;

CREATE FUNCTION admin_v1.withdraw_dataset(coefficient_id text, reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_by text := admin_v1.require_maintainer();
BEGIN
    PERFORM admin.withdraw_coefficient(coefficient_id, reason, v_by);
    RETURN jsonb_build_object('withdrawn', coefficient_id);
EXCEPTION WHEN raise_exception OR no_data_found OR integrity_constraint_violation THEN
    PERFORM admin_v1.fail(SQLSTATE, SQLERRM); RETURN NULL;
END
$$;

CREATE FUNCTION admin_v1.withdraw_document(document_id text, reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_by text := admin_v1.require_maintainer(); n integer;
BEGIN
    n := admin.withdraw_document(document_id, reason, v_by);
    RETURN jsonb_build_object('document_id', document_id, 'coefficients_withdrawn', n);
EXCEPTION WHEN raise_exception OR no_data_found OR integrity_constraint_violation THEN
    PERFORM admin_v1.fail(SQLSTATE, SQLERRM); RETURN NULL;
END
$$;

CREATE FUNCTION admin_v1.update_document(document_id text, changes jsonb, reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_by text := admin_v1.require_maintainer();
BEGIN
    PERFORM admin.update_document(document_id, changes, reason, v_by);
    RETURN jsonb_build_object('updated', document_id);
EXCEPTION WHEN raise_exception OR no_data_found OR check_violation OR invalid_text_representation
          OR datatype_mismatch OR invalid_datetime_format THEN
    PERFORM admin_v1.fail(SQLSTATE, SQLERRM); RETURN NULL;
END
$$;

CREATE FUNCTION admin_v1.verify_dataset(coefficient_id text, checked_against text, notes text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_by text := admin_v1.require_maintainer();
BEGIN
    PERFORM admin.verify_coefficient(coefficient_id, checked_against, notes, v_by);
    RETURN jsonb_build_object('verified', coefficient_id);
EXCEPTION WHEN raise_exception OR no_data_found THEN
    PERFORM admin_v1.fail(SQLSTATE, SQLERRM); RETURN NULL;
END
$$;

CREATE FUNCTION admin_v1.set_classification(material_id text, scheme text, scheme_version text, code text,
                                            title text DEFAULT NULL, reason text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_by text := admin_v1.require_maintainer();
BEGIN
    PERFORM admin.set_classification(material_id, scheme, scheme_version, code, title, reason, v_by);
    RETURN jsonb_build_object('material_id', material_id, 'scheme', scheme, 'code', code);
EXCEPTION WHEN raise_exception OR check_violation OR foreign_key_violation OR not_null_violation THEN
    PERFORM admin_v1.fail(SQLSTATE, SQLERRM); RETURN NULL;
END
$$;

CREATE FUNCTION admin_v1.remove_classification(material_id text, scheme text, code text, reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_by text := admin_v1.require_maintainer();
BEGIN
    PERFORM admin.remove_classification(material_id, scheme, code, reason, v_by);
    RETURN jsonb_build_object('removed', code);
EXCEPTION WHEN raise_exception OR no_data_found THEN
    PERFORM admin_v1.fail(SQLSTATE, SQLERRM); RETURN NULL;
END
$$;

CREATE FUNCTION admin_v1.quality_issues(check_name text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
    PERFORM admin_v1.require_maintainer();
    RETURN (SELECT coalesce(jsonb_agg(to_jsonb(q) ORDER BY q.check_name, q.entity_id), '[]')
            FROM admin.quality_issues q WHERE quality_issues.check_name IS NULL OR q.check_name = quality_issues.check_name);
END
$$;

CREATE FUNCTION admin_v1.recent_changes(max_rows integer DEFAULT 100) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
    PERFORM admin_v1.require_maintainer();
    RETURN (SELECT coalesce(jsonb_agg(to_jsonb(l) ORDER BY l.id DESC), '[]')
            FROM (SELECT id, occurred_at, admin.display_name(actor) AS actor, entity_type, entity_id, action, reason,
                         related_id, run_id, details
                  FROM admin.change_log ORDER BY id DESC LIMIT least(coalesce(max_rows, 100), 1000)) l);
END
$$;

-- -----------------------------------------------------------------------------
-- Privileges: admin_v1 for signed-in users (each function then checks the
-- maintainer list); nothing else of the admin or ingestion schemas.
-- -----------------------------------------------------------------------------
REVOKE ALL ON SCHEMA admin_v1 FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA admin_v1 FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA admin FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA ingestion FROM PUBLIC;
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon')
       AND EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
        REVOKE ALL ON SCHEMA admin_v1 FROM anon;
        REVOKE ALL ON ALL FUNCTIONS IN SCHEMA admin_v1 FROM anon;
        REVOKE ALL ON ALL TABLES IN SCHEMA admin FROM anon, authenticated;
        REVOKE ALL ON ALL FUNCTIONS IN SCHEMA admin FROM anon, authenticated;
        REVOKE ALL ON ALL FUNCTIONS IN SCHEMA ingestion FROM anon, authenticated;
        GRANT USAGE ON SCHEMA admin_v1 TO authenticated;
        GRANT EXECUTE ON FUNCTION admin_v1.whoami(), admin_v1.overview(integer), admin_v1.runs(text, integer),
            admin_v1.run(bigint), admin_v1.review_queue(), admin_v1.match_record(bigint, text),
            admin_v1.exclude_record(bigint, text), admin_v1.approve_run(bigint, text, boolean),
            admin_v1.reject_run(bigint, text), admin_v1.correct_dataset(text, jsonb, text),
            admin_v1.withdraw_dataset(text, text), admin_v1.withdraw_document(text, text),
            admin_v1.update_document(text, jsonb, text), admin_v1.verify_dataset(text, text, text),
            admin_v1.set_classification(text, text, text, text, text, text),
            admin_v1.remove_classification(text, text, text, text), admin_v1.quality_issues(text),
            admin_v1.recent_changes(integer)
            TO authenticated;
    END IF;
END
$$;
