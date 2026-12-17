-- =============================================================================
-- Stage 7 (part 1): maintainer access, change history, corrections that never
-- overwrite, registry verification and classification mappings.
--
-- - admin.maintainer: the short list of people allowed to administer the
--   registry (Supabase Auth, matched on the signed-in email). No public sign-up.
-- - admin.change_log: who did what, when and why, for every coefficient and
--   document (written by triggers, so no path is missed) and for every
--   administrative action (written by the workflow functions).
-- - Published coefficients are never overwritten or deleted: a correction is a
--   new coefficient that supersedes the old one (superseded_by, status_reason);
--   a withdrawal only changes the status. Triggers enforce this.
-- - coefficient_verification: the registry's own check that a record was
--   transcribed and mapped correctly (distinct from the source's third-party
--   verification on source_document).
-- - material_classification: Uniclass, NATSPEC and IFC codes per material.
-- - api_v1, additively: status history fields and registry check on datasets,
--   classifications on materials, and dataset_history().
-- =============================================================================

CREATE SCHEMA admin;
REVOKE ALL ON SCHEMA admin FROM PUBLIC;
COMMENT ON SCHEMA admin IS 'Maintainer list, change history and administrative functions. Not exposed through the API.';

-- -----------------------------------------------------------------------------
-- Maintainers
-- -----------------------------------------------------------------------------
CREATE TABLE admin.maintainer (
    email       text PRIMARY KEY CHECK (email = lower(btrim(email)) AND email ~ '^[^@\s]+@[^@\s]+$'),
    name        text NOT NULL CHECK (btrim(name) <> ''),   -- shown in the public change history (never the email)
    active      boolean NOT NULL DEFAULT true,
    added_at    timestamptz NOT NULL DEFAULT now(),
    added_by    text NOT NULL,
    removed_at  timestamptz,
    removed_by  text,
    CONSTRAINT ck_maintainer_removed CHECK (active = (removed_at IS NULL))
);
COMMENT ON TABLE admin.maintainer IS 'People allowed to administer the registry, matched on the email of their Supabase Auth session.';

-- -----------------------------------------------------------------------------
-- Change history and audit log
-- -----------------------------------------------------------------------------
CREATE TABLE admin.change_log (
    id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    occurred_at  timestamptz NOT NULL DEFAULT now(),
    actor        text NOT NULL,          -- maintainer email, a name given to the CLI, or a system actor
    entity_type  text NOT NULL CHECK (entity_type IN ('coefficient', 'document', 'run', 'staged_record',
                                                      'material', 'maintainer')),
    entity_id    text NOT NULL,
    action       text NOT NULL,          -- created, imported, corrected, superseded, withdrawn, updated, verified, ...
    reason       text,
    related_id   text,                   -- e.g. the coefficient that supersedes this one
    run_id       bigint,                 -- the ingestion run, where the change came from one
    details      jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(details) = 'object')
);
CREATE INDEX ix_change_log_entity ON admin.change_log (entity_type, entity_id, occurred_at);
CREATE INDEX ix_change_log_related ON admin.change_log (related_id) WHERE related_id IS NOT NULL;
CREATE INDEX ix_change_log_time ON admin.change_log (occurred_at DESC);
COMMENT ON TABLE admin.change_log IS
    'Append-only history of every change to coefficients and documents, and of every administrative action.';

-- The change log is append-only.
CREATE FUNCTION admin.change_log_append_only() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
    RAISE EXCEPTION 'the change history is append-only';
END
$$;
CREATE TRIGGER trg_change_log_append_only BEFORE UPDATE OR DELETE ON admin.change_log
    FOR EACH ROW EXECUTE FUNCTION admin.change_log_append_only();

-- Context of the current change, set by the workflow functions for the rest
-- of the transaction (or, with p_local false, the session, for bulk loads
-- run statement by statement): registry.actor, registry.action,
-- registry.reason, registry.related_id, registry.run_id.
CREATE FUNCTION admin.context(p_key text) RETURNS text
LANGUAGE sql STABLE SET search_path = '' AS $$
    SELECT nullif(current_setting('registry.' || p_key, true), '')
$$;

CREATE FUNCTION admin.set_context(p_actor text, p_action text, p_reason text DEFAULT NULL,
                                  p_run_id bigint DEFAULT NULL, p_related_id text DEFAULT NULL,
                                  p_local boolean DEFAULT true) RETURNS void
LANGUAGE sql SET search_path = '' AS $$
    SELECT set_config('registry.actor', coalesce(p_actor, ''), p_local),
           set_config('registry.action', coalesce(p_action, ''), p_local),
           set_config('registry.reason', coalesce(p_reason, ''), p_local),
           set_config('registry.run_id', coalesce(p_run_id::text, ''), p_local),
           set_config('registry.related_id', coalesce(p_related_id, ''), p_local);
$$;

CREATE FUNCTION admin.clear_context(p_local boolean DEFAULT true) RETURNS void
LANGUAGE sql SET search_path = '' AS $$
    SELECT admin.set_context(NULL, NULL, NULL, NULL, NULL, p_local);
$$;

-- A UUIDv7 (time-ordered), the registry's id format, for records created in SQL.
CREATE FUNCTION admin.uuid7() RETURNS text
LANGUAGE sql VOLATILE SET search_path = '' AS $$
    SELECT encode(set_bit(set_bit(overlay(uuid_send(gen_random_uuid())
                  PLACING substring(int8send(floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint) FROM 3)
                  FROM 1 FOR 6), 52, 1), 53, 1), 'hex')::uuid::text
$$;

-- The claims of the API request's JWT (PostgREST sets request.jwt.claims); {} outside the API.
CREATE FUNCTION admin.jwt_claims() RETURNS jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
    SELECT coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb, '{}'::jsonb)
$$;

-- The signed-in maintainer's email, or NULL if the request is not from an active maintainer.
CREATE FUNCTION admin.current_maintainer() RETURNS text
LANGUAGE sql STABLE SET search_path = '' AS $$
    SELECT m.email
    FROM admin.maintainer m
    WHERE admin.jwt_claims() ->> 'role' = 'authenticated'
      AND m.email = lower(admin.jwt_claims() ->> 'email')
      AND m.active
$$;

-- Who is making the current change: the workflow's actor, else the API user, else the database user.
CREATE FUNCTION admin.actor() RETURNS text
LANGUAGE sql STABLE SET search_path = '' AS $$
    SELECT coalesce(admin.context('actor'), lower(admin.jwt_claims() ->> 'email'), session_user::text)
$$;

-- The name shown publicly for an actor: a maintainer's name, never their email.
CREATE FUNCTION admin.display_name(p_actor text) RETURNS text
LANGUAGE sql STABLE SET search_path = '' AS $$
    SELECT coalesce((SELECT name FROM admin.maintainer WHERE email = lower(p_actor)),
                    CASE WHEN p_actor ~ '@' THEN 'a maintainer' ELSE p_actor END)
$$;

CREATE FUNCTION admin.log(p_entity_type text, p_entity_id text, p_action text, p_reason text DEFAULT NULL,
                          p_related_id text DEFAULT NULL, p_details jsonb DEFAULT '{}'::jsonb) RETURNS void
LANGUAGE sql SET search_path = '' AS $$
    INSERT INTO admin.change_log (actor, entity_type, entity_id, action, reason, related_id, run_id, details)
    VALUES (admin.actor(), p_entity_type, p_entity_id, p_action, coalesce(p_reason, admin.context('reason')),
            p_related_id, admin.context('run_id')::bigint, coalesce(p_details, '{}'::jsonb));
$$;

-- Maintainer list: managed in SQL by the database owner (see docs/administration.md).
CREATE FUNCTION admin.add_maintainer(p_email text, p_name text) RETURNS void
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
    INSERT INTO admin.maintainer (email, name, added_by) VALUES (lower(btrim(p_email)), p_name, admin.actor())
    ON CONFLICT (email) DO UPDATE SET name = excluded.name, active = true, removed_at = NULL, removed_by = NULL;
    PERFORM admin.log('maintainer', lower(btrim(p_email)), 'maintainer added', NULL, NULL, jsonb_build_object('name', p_name));
END
$$;

CREATE FUNCTION admin.remove_maintainer(p_email text, p_reason text) RETURNS void
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
    UPDATE admin.maintainer SET active = false, removed_at = now(), removed_by = admin.actor()
    WHERE email = lower(btrim(p_email)) AND active;
    IF NOT FOUND THEN RAISE EXCEPTION 'no active maintainer %', p_email; END IF;
    PERFORM admin.log('maintainer', lower(btrim(p_email)), 'maintainer removed', p_reason);
END
$$;

-- -----------------------------------------------------------------------------
-- Coefficients: status history columns and the uniqueness rule
-- -----------------------------------------------------------------------------
ALTER TABLE carbon_coefficient
    ADD COLUMN superseded_by     text REFERENCES carbon_coefficient (id) DEFERRABLE INITIALLY DEFERRED,
    ADD COLUMN status_reason     text,
    ADD COLUMN status_changed_at timestamptz;
COMMENT ON COLUMN carbon_coefficient.superseded_by IS 'The coefficient that replaces this one (a correction or a newer document version).';
COMMENT ON COLUMN carbon_coefficient.status_reason IS 'Why the coefficient was superseded or withdrawn.';

-- A source record and indicator can have only one ACTIVE coefficient; corrections
-- add a new row and keep the superseded one. Same name as the old constraint.
ALTER TABLE carbon_coefficient DROP CONSTRAINT uq_coefficient_source_record;
CREATE UNIQUE INDEX uq_coefficient_source_record ON carbon_coefficient (source_document_id, source_record_id, gwp_indicator)
    WHERE status = 'active';
CREATE INDEX ix_coefficient_source_record ON carbon_coefficient (source_document_id, source_record_id, gwp_indicator);

-- Published values are never overwritten and datasets are never deleted.
-- Allowed: status active -> superseded or withdrawn, superseded -> withdrawn;
-- setting superseded_by once; the status reason and time.
CREATE FUNCTION admin.guard_coefficient() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE
    v_fixed constant text[] := ARRAY['status', 'superseded_by', 'status_reason', 'status_changed_at', 'updated_at'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'datasets are never deleted: withdraw coefficient % instead', OLD.id
            USING ERRCODE = 'integrity_constraint_violation';
    END IF;
    IF (to_jsonb(NEW) - v_fixed) IS DISTINCT FROM (to_jsonb(OLD) - v_fixed) THEN
        RAISE EXCEPTION 'published values are never overwritten: correct coefficient % with a new coefficient that supersedes it', OLD.id
            USING ERRCODE = 'integrity_constraint_violation';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status THEN
        IF NOT ((OLD.status = 'active' AND NEW.status IN ('superseded', 'withdrawn'))
                OR (OLD.status = 'superseded' AND NEW.status = 'withdrawn')) THEN
            RAISE EXCEPTION 'coefficient % cannot change from % to %', OLD.id, OLD.status, NEW.status
                USING ERRCODE = 'integrity_constraint_violation';
        END IF;
        NEW.status_changed_at := now();
        NEW.status_reason := coalesce(NEW.status_reason, admin.context('reason'));
    END IF;
    IF OLD.superseded_by IS NOT NULL AND NEW.superseded_by IS DISTINCT FROM OLD.superseded_by THEN
        RAISE EXCEPTION 'coefficient % is already superseded by %', OLD.id, OLD.superseded_by
            USING ERRCODE = 'integrity_constraint_violation';
    END IF;
    RETURN NEW;
END
$$;
CREATE TRIGGER trg_carbon_coefficient_guard BEFORE UPDATE OR DELETE ON carbon_coefficient
    FOR EACH ROW EXECUTE FUNCTION admin.guard_coefficient();

-- The modules of a published coefficient are part of its value.
CREATE FUNCTION admin.guard_coefficient_module() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
    RAISE EXCEPTION 'the life-cycle modules of a published coefficient are never changed: correct it instead'
        USING ERRCODE = 'integrity_constraint_violation';
END
$$;
CREATE TRIGGER trg_carbon_coefficient_module_guard BEFORE UPDATE OR DELETE ON carbon_coefficient_module
    FOR EACH ROW EXECUTE FUNCTION admin.guard_coefficient_module();

-- Documents keep their history too: never deleted; metadata corrections are logged.
CREATE FUNCTION admin.guard_document() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
    RAISE EXCEPTION 'source documents are never deleted: withdraw their coefficients instead'
        USING ERRCODE = 'integrity_constraint_violation';
END
$$;
CREATE TRIGGER trg_source_document_guard BEFORE DELETE ON source_document
    FOR EACH ROW EXECUTE FUNCTION admin.guard_document();

-- -----------------------------------------------------------------------------
-- History triggers: every insert and status change, whatever the path
-- -----------------------------------------------------------------------------
CREATE FUNCTION admin.log_coefficient_change() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM admin.log('coefficient', NEW.id, coalesce(admin.context('action'), 'created'), NULL,
                          admin.context('related_id'),
                          jsonb_build_object('material_id', NEW.material_id, 'source_document_id', NEW.source_document_id,
                                             'source_record_id', NEW.source_record_id, 'gwp_indicator', NEW.gwp_indicator,
                                             'status', NEW.status));
    ELSIF NEW.status IS DISTINCT FROM OLD.status THEN
        PERFORM admin.log('coefficient', NEW.id, NEW.status, NEW.status_reason, NEW.superseded_by,
                          jsonb_build_object('previous_status', OLD.status));
    ELSIF NEW.superseded_by IS DISTINCT FROM OLD.superseded_by THEN
        PERFORM admin.log('coefficient', NEW.id, 'linked to successor', NEW.status_reason, NEW.superseded_by);
    END IF;
    RETURN NULL;
END
$$;
CREATE TRIGGER trg_carbon_coefficient_history AFTER INSERT OR UPDATE ON carbon_coefficient
    FOR EACH ROW EXECUTE FUNCTION admin.log_coefficient_change();

CREATE FUNCTION admin.log_document_change() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_changes jsonb;
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM admin.log('document', NEW.id, coalesce(admin.context('action'), 'created'), NULL, NULL,
                          jsonb_build_object('data_source_id', NEW.data_source_id, 'external_id', NEW.external_id,
                                             'version', NEW.version));
    ELSE
        SELECT jsonb_object_agg(n.key, jsonb_build_object('old', o.value, 'new', n.value))
          INTO v_changes
          FROM jsonb_each(to_jsonb(NEW)) n
          JOIN jsonb_each(to_jsonb(OLD)) o ON o.key = n.key
         WHERE n.value IS DISTINCT FROM o.value;
        IF v_changes IS NOT NULL THEN
            PERFORM admin.log('document', NEW.id, 'updated', NULL, NULL, jsonb_build_object('changes', v_changes));
        END IF;
    END IF;
    RETURN NULL;
END
$$;
CREATE TRIGGER trg_source_document_history AFTER INSERT OR UPDATE ON source_document
    FOR EACH ROW EXECUTE FUNCTION admin.log_document_change();

-- Records that existed before the history began.
INSERT INTO admin.change_log (occurred_at, actor, entity_type, entity_id, action, details)
SELECT created_at, 'registry (before change history)', 'coefficient', id, 'created',
       jsonb_build_object('material_id', material_id, 'source_document_id', source_document_id,
                          'source_record_id', source_record_id, 'gwp_indicator', gwp_indicator, 'status', status)
FROM carbon_coefficient;
INSERT INTO admin.change_log (occurred_at, actor, entity_type, entity_id, action, details)
SELECT coalesce(retrieved_at, now()), 'registry (before change history)', 'document', id, 'created',
       jsonb_build_object('data_source_id', data_source_id, 'external_id', external_id, 'version', version)
FROM source_document;

-- -----------------------------------------------------------------------------
-- Registry verification: the registry's own check of each record
-- -----------------------------------------------------------------------------
CREATE TABLE coefficient_verification (
    coefficient_id   text PRIMARY KEY REFERENCES carbon_coefficient (id),
    transcribed_by   text NOT NULL CHECK (btrim(transcribed_by) <> ''),  -- who or what entered the record
    transcribed_on   date NOT NULL,
    checked_by       text,            -- who checked it against the source (NULL: not checked yet)
    checked_on       date,
    checked_against  text,            -- the file, page or row it was checked against
    result           text CHECK (result IN ('match', 'approved')),
                     -- match: every field checked against the source; approved: an automated import approved as a run
    notes            text,
    CONSTRAINT ck_verification_check CHECK ((checked_by IS NULL) = (checked_on IS NULL)
                                            AND (checked_by IS NULL) = (result IS NULL))
);
COMMENT ON TABLE coefficient_verification IS
    'The registry''s check that a record was transcribed and mapped correctly. Distinct from the source''s own third-party verification (source_document.third_party_verified).';

-- -----------------------------------------------------------------------------
-- Classification mappings
-- -----------------------------------------------------------------------------
CREATE TABLE material_classification (
    material_id     text NOT NULL REFERENCES material (id),
    scheme          text NOT NULL CHECK (scheme IN ('Uniclass', 'NATSPEC', 'IFC')),
    scheme_version  text NOT NULL CHECK (btrim(scheme_version) <> ''),  -- e.g. 'Uniclass 2015 Pr v1.30', 'IFC4.3 ADD2'
    code            text NOT NULL CHECK (btrim(code) <> ''),            -- e.g. 'Pr_20_93_52_15', 'IfcSlab'
    title           text,
    notes           text,
    PRIMARY KEY (material_id, scheme, code)
);
CREATE INDEX ix_material_classification_code ON material_classification (scheme, code);
COMMENT ON TABLE material_classification IS 'Codes of external classification schemes (Uniclass, NATSPEC, IFC) for each registry material.';

-- Same access rules as the other public tables: readable only through api_v1.
ALTER TABLE coefficient_verification ENABLE ROW LEVEL SECURITY;
ALTER TABLE material_classification ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Public read access" ON coefficient_verification FOR SELECT USING (true);
CREATE POLICY "Public read access" ON material_classification FOR SELECT USING (true);

-- -----------------------------------------------------------------------------
-- API (additive): datasets gain their status history and registry check;
-- materials gain their classifications; a dataset's history.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW api_v1.datasets AS
SELECT c.id                              AS coefficient_id,
       c.status,
       m.id                              AS material_id,
       m.name                            AS material_name,
       p.id                              AS product_id,
       p.name                            AS product_name,
       p.product_code,
       mf.id                             AS manufacturer_id,
       mf.name                           AS manufacturer_name,
       c.product_id IS NOT NULL          AS is_product_specific,
       c.data_specificity,
       CASE WHEN w.reason IS NULL THEN c.gwp_value END          AS gwp_value,
       'kgCO2e/' || c.unit               AS gwp_unit,
       c.unit,
       CASE WHEN w.reason IS NULL THEN c.declared_value END     AS declared_value,
       c.declared_value_unit,
       c.declared_quantity,
       c.declared_unit,
       CASE WHEN w.reason IS NULL THEN c.normalisation_note END AS normalisation_note,
       c.gwp_indicator,
       c.characterisation_method,
       c.system_boundary,
       mods.modules,
       c.geography_code,
       g.name                            AS geography_name,
       g.is_australian,
       st.code                           AS source_type,
       st.priority_rank                  AS source_priority,
       ds.id                             AS data_source_id,
       ds.name                           AS data_source_name,
       ds.publisher,
       d.id                              AS source_document_id,
       d.external_id                     AS source_identifier,
       d.title                           AS document_title,
       d.version                         AS dataset_version,
       d.standard,
       d.pcr,
       d.third_party_verified,
       d.publication_date,
       d.valid_from,
       d.valid_until,
       coalesce(c.source_url, d.url)     AS source_url,
       c.source_record_id,
       c.source_record_name,
       d.retrieved_at,
       CASE WHEN w.reason IS NULL THEN c.source_attributes END  AS source_attributes,
       d.source_attributes               AS document_attributes,
       ds.licence,
       ds.redistribution,
       w.reason IS NOT NULL              AS value_withheld,
       w.reason                          AS withheld_reason,
       ds.attribution,
       -- stage 7 (additive): status history and the registry's own check
       c.superseded_by,
       c.status_reason,
       c.status_changed_at,
       v.checked_by                      AS registry_checked_by,
       v.checked_on                      AS registry_checked_on,
       v.result                          AS registry_check_result
FROM public.carbon_coefficient c
JOIN public.material          m  ON m.id = c.material_id
LEFT JOIN public.product      p  ON p.id = c.product_id
LEFT JOIN public.manufacturer mf ON mf.id = p.manufacturer_id
JOIN public.source_document   d  ON d.id = c.source_document_id
JOIN public.data_source       ds ON ds.id = d.data_source_id
JOIN public.source_type       st ON st.code = ds.source_type
JOIN public.geography         g  ON g.code = c.geography_code
LEFT JOIN public.coefficient_verification v ON v.coefficient_id = c.id
CROSS JOIN LATERAL (SELECT api_internal.withheld_reason(ds.redistribution) AS reason) w
LEFT JOIN LATERAL (
    SELECT array_agg(cm.module_code ORDER BY lm.sort_order) AS modules
    FROM public.carbon_coefficient_module cm
    JOIN public.lifecycle_module lm ON lm.code = cm.module_code
    WHERE cm.coefficient_id = c.id
) mods ON true;

COMMENT ON VIEW api_v1.datasets IS
    'Every carbon dataset (all statuses), one flat row each, with value, scope, provenance, status history and the registry''s check. Values from sources not classified allowed are withheld (value_withheld). Superseded and withdrawn datasets stay retrievable by id; the selection engine uses active datasets only.';

CREATE OR REPLACE VIEW api_v1.materials AS
SELECT m.id,
       m.name,
       m.description,
       m.category_id,
       cat.name AS category_name,
       cat.path AS category_path,
       m.functional_unit,
       (SELECT count(*) FROM public.carbon_coefficient c
        WHERE c.material_id = m.id AND c.status = 'active') AS dataset_count,
       (SELECT count(*) FROM public.carbon_coefficient c
        WHERE c.material_id = m.id AND c.status = 'active' AND c.product_id IS NOT NULL) AS product_dataset_count,
       -- stage 7 (additive)
       coalesce((SELECT jsonb_agg(jsonb_build_object('scheme', mc.scheme, 'scheme_version', mc.scheme_version,
                                                     'code', mc.code, 'title', mc.title)
                                  ORDER BY mc.scheme, mc.code)
                 FROM public.material_classification mc WHERE mc.material_id = m.id), '[]'::jsonb) AS classifications
FROM public.material m
JOIN api_v1.categories cat ON cat.id = m.category_id;

CREATE VIEW api_v1.material_classifications AS
SELECT mc.material_id, m.name AS material_name, mc.scheme, mc.scheme_version, mc.code, mc.title, mc.notes
FROM public.material_classification mc
JOIN public.material m ON m.id = mc.material_id;
COMMENT ON VIEW api_v1.material_classifications IS 'External classification codes (Uniclass, NATSPEC, IFC) mapped to registry materials.';

-- GET /datasets/{id}/history: the dataset's events, its document's events, and
-- the corrections that replaced it. Actors are shown by name, never by email.
CREATE FUNCTION api_v1.dataset_history(coefficient_id text)
RETURNS TABLE (occurred_at timestamptz, entity_type text, entity_id text, action text,
               actor text, reason text, related_id text, run_id bigint)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_document text;
BEGIN
    SELECT c.source_document_id INTO v_document FROM public.carbon_coefficient c WHERE c.id = dataset_history.coefficient_id;
    IF NOT FOUND THEN
        PERFORM api_internal.raise_http(404, 'not_found', 'Unknown dataset: ' || coalesce(dataset_history.coefficient_id, 'null'),
                                        'parameter: coefficient_id');
    END IF;
    RETURN QUERY
    SELECT l.occurred_at, l.entity_type, l.entity_id, l.action, admin.display_name(l.actor), l.reason, l.related_id, l.run_id
    FROM admin.change_log l
    WHERE (l.entity_type = 'coefficient' AND (l.entity_id = dataset_history.coefficient_id
                                              OR l.related_id = dataset_history.coefficient_id))
       OR (l.entity_type = 'document' AND l.entity_id = v_document)
    ORDER BY l.occurred_at, l.id;
END
$$;
COMMENT ON FUNCTION api_v1.dataset_history IS
    'GET /datasets/{id}/history: created, imported, corrected, superseded, withdrawn and verified events, with dates, the person responsible and the reason.';

-- -----------------------------------------------------------------------------
-- Privileges
-- -----------------------------------------------------------------------------
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA admin FROM PUBLIC;
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon')
       AND EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
        REVOKE ALL ON SCHEMA admin FROM anon, authenticated;
        REVOKE ALL ON ALL TABLES IN SCHEMA admin FROM anon, authenticated;
        REVOKE ALL ON ALL SEQUENCES IN SCHEMA admin FROM anon, authenticated;
        REVOKE ALL ON coefficient_verification, material_classification FROM anon, authenticated;
        GRANT SELECT ON api_v1.datasets, api_v1.materials, api_v1.material_classifications TO anon, authenticated;
        GRANT EXECUTE ON FUNCTION api_v1.dataset_history(text) TO anon, authenticated;
    END IF;
END
$$;
