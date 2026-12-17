-- =============================================================================
-- Stage 6: ingestion staging area
--
-- A private schema where the ingestion framework (ingestion/ in the repository)
-- records each import run, each retrieved file and each extracted record.
-- Connectors write only here. Records reach the published tables only when a
-- maintainer approves a run with ingestion.approve(), which publishes it in
-- one transaction and records who approved it and when.
--
-- The schema is not exposed through the API: no grants to the Supabase API
-- roles, and EXECUTE on its functions is revoked from PUBLIC.
--
-- Natural keys (no duplicates on re-import):
--   documents     (data_source_id, external_id, version)
--   coefficients  (document, source_record_id, gwp_indicator)
-- A new version of a document is a new document; publishing it marks the
-- active coefficients of the earlier versions of the same document series as
-- superseded. A series is source_attributes.document_series where set (for
-- example an EPD registration number without its version suffix), otherwise
-- the external_id without a version suffix (':002').
-- =============================================================================

CREATE SCHEMA ingestion;
REVOKE ALL ON SCHEMA ingestion FROM PUBLIC;
COMMENT ON SCHEMA ingestion IS
    'Private staging area for the ingestion framework. Not exposed through the API.';

CREATE TABLE ingestion.import_run (
    id                 bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    data_source_id     text NOT NULL REFERENCES public.data_source (id),
    connector          text NOT NULL CHECK (btrim(connector) <> ''),
    connector_version  text NOT NULL CHECK (btrim(connector_version) <> ''),
    options            jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(options) = 'object'),
    started_at         timestamptz NOT NULL DEFAULT now(),
    finished_at        timestamptz,
    outcome            text NOT NULL DEFAULT 'running'
                       CHECK (outcome IN ('running', 'staged', 'no_changes', 'failed', 'approved', 'rejected')),
    counts             jsonb NOT NULL DEFAULT '{}'::jsonb,
    error              text,
    reviewed_by        text,
    reviewed_at        timestamptz,
    review_note        text,
    CONSTRAINT ck_import_run_review CHECK (
        (outcome IN ('approved', 'rejected')) = (reviewed_by IS NOT NULL AND reviewed_at IS NOT NULL))
);
COMMENT ON TABLE ingestion.import_run IS 'One run of a connector: source, time, connector version, outcome, counts and review.';

CREATE TABLE ingestion.retrieved_file (
    id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_id        bigint NOT NULL REFERENCES ingestion.import_run (id) ON DELETE CASCADE,
    location      text NOT NULL CHECK (btrim(location) <> ''),  -- URL, or the file name of a file supplied locally
    retrieved_at  timestamptz NOT NULL,
    sha256        text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    bytes         bigint NOT NULL CHECK (bytes >= 0),
    media_type    text,
    unchanged     boolean NOT NULL DEFAULT false  -- same content as a file already published; not extracted
);
COMMENT ON TABLE ingestion.retrieved_file IS 'Each file or response retrieved by a run. Only the location and hash are kept, never the content.';

CREATE TABLE ingestion.staged_record (
    id                        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_id                    bigint NOT NULL REFERENCES ingestion.import_run (id) ON DELETE CASCADE,
    file_id                   bigint REFERENCES ingestion.retrieved_file (id) ON DELETE CASCADE,
    external_id               text NOT NULL,
    version                   text NOT NULL,
    source_record_id          text NOT NULL,
    gwp_indicator             text NOT NULL,
    record_name               text,
    material_id               text,       -- NULL: not matched with confidence (review queue)
    match_method              text,
    extraction_method         text NOT NULL,
    requires_review           boolean NOT NULL DEFAULT false,  -- e.g. values extracted from a PDF
    document                  jsonb NOT NULL CHECK (jsonb_typeof(document) = 'object'),
    coefficient               jsonb NOT NULL CHECK (jsonb_typeof(coefficient) = 'object'),
    product                   jsonb CHECK (product IS NULL OR jsonb_typeof(product) = 'object'),
    manufacturer              jsonb CHECK (manufacturer IS NULL OR jsonb_typeof(manufacturer) = 'object'),
    errors                    jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(errors) = 'array'),
    change                    text CHECK (change IN ('new', 'changed', 'unchanged', 'unmatched', 'rejected')),
    changed_fields            jsonb,
    published_coefficient_id  text
);
CREATE UNIQUE INDEX uq_staged_record_key ON ingestion.staged_record
    (run_id, external_id, version, source_record_id, gwp_indicator) WHERE errors = '[]'::jsonb;
CREATE INDEX ix_staged_record_run ON ingestion.staged_record (run_id);
COMMENT ON TABLE ingestion.staged_record IS
    'Each extracted record with its mapping, validation results and change status against the published data.';

-- -----------------------------------------------------------------------------
-- Classification against the published data
-- -----------------------------------------------------------------------------

-- Fields compared to decide whether a staged coefficient differs from the
-- published one with the same natural key.
CREATE FUNCTION ingestion.coefficient_diff(p_staged jsonb, p_material text, p_product_name text,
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
        UNION ALL SELECT 'status', to_jsonb(pub.status), to_jsonb('active'::text), pub.status = 'active' FROM pub
    )
    SELECT coalesce(jsonb_object_agg(field, jsonb_build_object('published', old, 'staged', new)) FILTER (WHERE NOT coalesce(same, false)),
                    '{}'::jsonb)
    FROM pairs
$$;

-- Validate each staged record against the reference data, then classify it:
-- rejected (errors), unmatched (no material), new, changed or unchanged.
CREATE FUNCTION ingestion.classify(p_run_id bigint) RETURNS void
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE
    r record;
    v_source text;
    v_errors jsonb;
    v_doc_id text;
    v_pub_id text;
    v_diff jsonb;
    v_unit text;
BEGIN
    SELECT data_source_id INTO v_source FROM ingestion.import_run WHERE id = p_run_id;
    FOR r IN SELECT * FROM ingestion.staged_record WHERE run_id = p_run_id ORDER BY id LOOP
        -- the database checks what the connector already validated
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

        v_doc_id := NULL; v_pub_id := NULL; v_diff := NULL;
        IF v_errors = '[]'::jsonb AND r.material_id IS NOT NULL THEN
            SELECT id INTO v_doc_id FROM public.source_document
            WHERE data_source_id = v_source AND external_id = r.external_id AND version = r.version;
            IF v_doc_id IS NOT NULL THEN
                SELECT id INTO v_pub_id FROM public.carbon_coefficient
                WHERE source_document_id = v_doc_id AND source_record_id = r.source_record_id
                  AND gwp_indicator = r.gwp_indicator;
            END IF;
            IF v_pub_id IS NOT NULL THEN
                v_diff := ingestion.coefficient_diff(r.coefficient, r.material_id, r.product ->> 'name', v_pub_id);
            END IF;
        END IF;

        UPDATE ingestion.staged_record SET
            errors = v_errors,
            change = CASE WHEN v_errors <> '[]'::jsonb THEN 'rejected'
                          WHEN r.material_id IS NULL THEN 'unmatched'
                          WHEN v_pub_id IS NULL THEN 'new'
                          WHEN v_diff = '{}'::jsonb THEN 'unchanged'
                          ELSE 'changed' END,
            changed_fields = NULLIF(v_diff, '{}'::jsonb),
            published_coefficient_id = coalesce(published_coefficient_id, v_pub_id)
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
            'requires_review', count(*) FILTER (WHERE requires_review AND change IN ('new', 'changed')),
            'ignored', coalesce((SELECT (counts ->> 'ignored')::int FROM ingestion.import_run WHERE id = p_run_id), 0))
        FROM ingestion.staged_record WHERE run_id = p_run_id)
    WHERE id = p_run_id;
END
$$;

-- -----------------------------------------------------------------------------
-- Staging a run (called by the framework with one JSON batch)
-- -----------------------------------------------------------------------------

-- batch: {data_source_id, connector, connector_version, options, ignored,
--         files: [{key, location, retrieved_at, sha256, bytes, media_type, unchanged}],
--         records: [{file_key, external_id, version, source_record_id, gwp_indicator, record_name,
--                    material_id, match_method, extraction_method, requires_review,
--                    document, coefficient, product, manufacturer, errors}]}
CREATE FUNCTION ingestion.stage(p_batch jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE
    v_run bigint;
    v_source text := p_batch ->> 'data_source_id';
    v_class text;
    f jsonb;
    v_file_ids jsonb := '{}'::jsonb;
    v_file_id bigint;
    c jsonb;
BEGIN
    SELECT redistribution INTO v_class FROM public.data_source WHERE id = v_source;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'data source % is not in the registry: add it with its licence review first', v_source;
    ELSIF v_class <> 'allowed' THEN
        RAISE EXCEPTION 'data source % is classified %, not allowed: it cannot be imported', v_source, v_class;
    END IF;

    INSERT INTO ingestion.import_run (data_source_id, connector, connector_version, options, counts)
    VALUES (v_source, p_batch ->> 'connector', p_batch ->> 'connector_version',
            coalesce(p_batch -> 'options', '{}'::jsonb),
            jsonb_build_object('ignored', coalesce((p_batch ->> 'ignored')::int, 0)))
    RETURNING id INTO v_run;

    FOR f IN SELECT * FROM jsonb_array_elements(coalesce(p_batch -> 'files', '[]'::jsonb)) LOOP
        INSERT INTO ingestion.retrieved_file (run_id, location, retrieved_at, sha256, bytes, media_type, unchanged)
        VALUES (v_run, f ->> 'location', (f ->> 'retrieved_at')::timestamptz, f ->> 'sha256',
                (f ->> 'bytes')::bigint, f ->> 'media_type', coalesce((f ->> 'unchanged')::boolean, false))
        RETURNING id INTO v_file_id;
        v_file_ids := v_file_ids || jsonb_build_object(f ->> 'key', v_file_id);
    END LOOP;

    FOR c IN SELECT * FROM jsonb_array_elements(coalesce(p_batch -> 'records', '[]'::jsonb)) LOOP
        INSERT INTO ingestion.staged_record (run_id, file_id, external_id, version, source_record_id, gwp_indicator,
                                             record_name, material_id, match_method, extraction_method, requires_review,
                                             document, coefficient, product, manufacturer, errors)
        VALUES (v_run, (v_file_ids ->> (c ->> 'file_key'))::bigint,
                coalesce(c ->> 'external_id', '?'), coalesce(c ->> 'version', '?'),
                coalesce(c ->> 'source_record_id', '?'), coalesce(c ->> 'gwp_indicator', '?'),
                c ->> 'record_name', c ->> 'material_id', c ->> 'match_method',
                coalesce(c ->> 'extraction_method', 'unknown'), coalesce((c ->> 'requires_review')::boolean, false),
                coalesce(c -> 'document', '{}'::jsonb), coalesce(c -> 'coefficient', '{}'::jsonb),
                NULLIF(c -> 'product', 'null'::jsonb), NULLIF(c -> 'manufacturer', 'null'::jsonb),
                coalesce(c -> 'errors', '[]'::jsonb));
    END LOOP;

    PERFORM ingestion.classify(v_run);
    UPDATE ingestion.import_run SET finished_at = now(),
        outcome = CASE WHEN (counts ->> 'new')::int + (counts ->> 'changed')::int
                            + (counts ->> 'unmatched')::int + (counts ->> 'rejected')::int = 0
                       THEN 'no_changes' ELSE 'staged' END
    WHERE id = v_run;
    RETURN ingestion.summary(v_run);
END
$$;

-- A run that failed before anything could be staged (fetch or extraction).
CREATE FUNCTION ingestion.record_failure(p_data_source_id text, p_connector text, p_connector_version text,
                                         p_options jsonb, p_error text) RETURNS bigint
LANGUAGE sql SET search_path = '' AS $$
    INSERT INTO ingestion.import_run (data_source_id, connector, connector_version, options, finished_at, outcome, error)
    VALUES (p_data_source_id, p_connector, p_connector_version, coalesce(p_options, '{}'::jsonb), now(), 'failed', p_error)
    RETURNING id
$$;

-- Hashes of files already published for a source: recorded on published
-- documents (source_attributes.file_sha256) or retrieved by an approved run.
CREATE FUNCTION ingestion.known_files(p_data_source_id text) RETURNS TABLE (sha256 text)
LANGUAGE sql STABLE SET search_path = '' AS $$
    SELECT source_attributes ->> 'file_sha256' FROM public.source_document
    WHERE data_source_id = p_data_source_id AND source_attributes ? 'file_sha256'
    UNION
    SELECT f.sha256 FROM ingestion.retrieved_file f
    JOIN ingestion.import_run r ON r.id = f.run_id
    WHERE r.data_source_id = p_data_source_id AND r.outcome = 'approved'
$$;

-- -----------------------------------------------------------------------------
-- Review
-- -----------------------------------------------------------------------------

CREATE FUNCTION ingestion.summary(p_run_id bigint) RETURNS jsonb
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
                       'extraction_method', s.extraction_method, 'requires_review', s.requires_review,
                       'changed_fields', s.changed_fields, 'errors', s.errors)
                   ORDER BY CASE s.change WHEN 'rejected' THEN 1 WHEN 'unmatched' THEN 2 WHEN 'changed' THEN 3
                                          WHEN 'new' THEN 4 ELSE 5 END, s.id)
            FROM ingestion.staged_record s WHERE s.run_id = r.id), '[]'::jsonb))
    FROM ingestion.import_run r WHERE r.id = p_run_id
$$;

-- Resolve a record from the review queue by naming its material.
CREATE FUNCTION ingestion.set_material(p_record_id bigint, p_material_id text, p_by text) RETURNS jsonb
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_run bigint; v_outcome text;
BEGIN
    SELECT s.run_id, r.outcome INTO v_run, v_outcome
    FROM ingestion.staged_record s JOIN ingestion.import_run r ON r.id = s.run_id WHERE s.id = p_record_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'staged record % not found', p_record_id; END IF;
    IF v_outcome NOT IN ('staged', 'no_changes') THEN
        RAISE EXCEPTION 'run % is %: only a run awaiting review can change', v_run, v_outcome;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.material WHERE id = p_material_id) THEN
        RAISE EXCEPTION 'unknown material %', p_material_id;
    END IF;
    UPDATE ingestion.staged_record SET
        material_id = p_material_id,
        match_method = 'manual: ' || p_by,
        coefficient = coefficient || jsonb_build_object('material_id', p_material_id),
        product = CASE WHEN product IS NULL THEN NULL ELSE product || jsonb_build_object('material_id', p_material_id) END
    WHERE id = p_record_id;
    PERFORM ingestion.classify(v_run);
    UPDATE ingestion.import_run SET outcome = 'staged' WHERE id = v_run AND outcome = 'no_changes'
        AND (counts ->> 'new')::int + (counts ->> 'changed')::int > 0;
    RETURN ingestion.summary(v_run);
END
$$;

CREATE FUNCTION ingestion.reject(p_run_id bigint, p_by text, p_note text) RETURNS jsonb
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
    UPDATE ingestion.import_run SET outcome = 'rejected', reviewed_by = p_by, reviewed_at = now(), review_note = p_note
    WHERE id = p_run_id AND outcome IN ('staged', 'no_changes');
    IF NOT FOUND THEN RAISE EXCEPTION 'run % is not awaiting review', p_run_id; END IF;
    RETURN ingestion.summary(p_run_id);
END
$$;

-- -----------------------------------------------------------------------------
-- Publication
-- -----------------------------------------------------------------------------

-- The series a document version belongs to: source_attributes.document_series
-- where set, otherwise the external id without a version suffix such as ':002'
-- (the International EPD System form, EPD-IES-0025330:002).
CREATE FUNCTION ingestion.document_series(p_external_id text, p_attributes jsonb) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
    SELECT coalesce(p_attributes ->> 'document_series', regexp_replace(p_external_id, ':[0-9]+$', ''))
$$;

-- Publish the new and changed records of a run in one transaction (the
-- function is atomic: any error rolls the whole publication back).
-- Unchanged records are skipped; unmatched and rejected records stay in the
-- review queue. Records that need review (values extracted from PDFs) are
-- published only when p_reviewed is true.
CREATE FUNCTION ingestion.approve(p_run_id bigint, p_by text, p_note text DEFAULT NULL,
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
    v_superseded int := 0;
    n int;
    d record;
BEGIN
    IF p_by IS NULL OR btrim(p_by) = '' THEN
        RAISE EXCEPTION 'name the reviewer who approves the run';
    END IF;
    SELECT * INTO v_run FROM ingestion.import_run WHERE id = p_run_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'run % not found', p_run_id; END IF;
    IF v_run.outcome NOT IN ('staged', 'no_changes') THEN
        RAISE EXCEPTION 'run % is %: only a staged run can be approved', p_run_id, v_run.outcome;
    END IF;

    -- the published data may have changed since the run was staged
    PERFORM ingestion.classify(p_run_id);

    IF NOT p_reviewed AND EXISTS (SELECT 1 FROM ingestion.staged_record WHERE run_id = p_run_id
                                  AND requires_review AND change IN ('new', 'changed')) THEN
        RAISE EXCEPTION 'run % has values that need review (extracted from PDFs): check each against its source, then approve with the review confirmed', p_run_id;
    END IF;

    FOR r IN SELECT * FROM ingestion.staged_record WHERE run_id = p_run_id AND change IN ('new', 'changed') ORDER BY id LOOP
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

        v_coef := r.coefficient || jsonb_build_object('material_id', r.material_id, 'product_id', v_prd,
                                                      'source_document_id', v_doc, 'status', 'active',
                                                      'source_record_id', r.source_record_id,
                                                      'gwp_indicator', r.gwp_indicator);
        IF r.change = 'new' THEN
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
        ELSE
            v_id := r.published_coefficient_id;
            UPDATE public.carbon_coefficient c SET
                material_id = s.material_id, product_id = s.product_id, source_record_name = s.source_record_name,
                source_url = s.source_url, geography_code = s.geography_code,
                characterisation_method = s.characterisation_method, system_boundary = s.system_boundary,
                data_specificity = s.data_specificity, declared_value = s.declared_value,
                declared_value_unit = coalesce(s.declared_value_unit, 'kgCO2e'), declared_quantity = s.declared_quantity,
                declared_unit = s.declared_unit, gwp_value = s.gwp_value, unit = s.unit,
                normalisation_factor = coalesce(s.normalisation_factor, 1), normalisation_note = s.normalisation_note,
                status = 'active', source_attributes = coalesce(s.source_attributes, '{}'::jsonb)
            FROM jsonb_populate_record(NULL::public.carbon_coefficient, v_coef) s
            WHERE c.id = v_id;
            DELETE FROM public.carbon_coefficient_module WHERE coefficient_id = v_id;
        END IF;
        INSERT INTO public.carbon_coefficient_module (coefficient_id, module_code)
        SELECT v_id, m FROM jsonb_array_elements_text(r.coefficient -> 'modules') m;

        UPDATE ingestion.staged_record SET published_coefficient_id = v_id WHERE id = r.id;
        v_published := v_published + 1;
    END LOOP;

    -- a new version supersedes the earlier versions of the same document series
    FOR d IN SELECT * FROM public.source_document WHERE id = ANY (v_new_docs) LOOP
        UPDATE public.carbon_coefficient c SET status = 'superseded'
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
        counts = counts || jsonb_build_object('published', v_published, 'superseded', v_superseded,
                                              'documents_added', cardinality(v_new_docs))
    WHERE id = p_run_id;
    RETURN ingestion.summary(p_run_id);
END
$$;

REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA ingestion FROM PUBLIC;

-- On Supabase, make sure no default privileges reach the API roles.
DO $revoke$
DECLARE r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('REVOKE ALL ON SCHEMA ingestion FROM %I', r);
            EXECUTE format('REVOKE ALL ON ALL TABLES IN SCHEMA ingestion FROM %I', r);
            EXECUTE format('REVOKE ALL ON ALL SEQUENCES IN SCHEMA ingestion FROM %I', r);
            EXECUTE format('REVOKE ALL ON ALL FUNCTIONS IN SCHEMA ingestion FROM %I', r);
        END IF;
    END LOOP;
END
$revoke$;
