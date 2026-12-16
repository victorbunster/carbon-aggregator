-- =============================================================================
-- Carbon Aggregator
-- Migration 3 of 3: access control.
--
-- Supabase publishes every table in the public schema through its REST and
-- GraphQL APIs, using the anon (public) and authenticated roles. The registry
-- is meant to be openly readable, but only maintainers may change it, so:
--
--   * row-level security (RLS) is on for every table;
--   * one policy per table allows SELECT for everyone;
--   * there are no INSERT, UPDATE or DELETE policies, so API clients cannot
--     write. Migrations, the seed and the service_role key bypass RLS and
--     remain able to load data.
--
-- The policies are written without role names so that this migration also
-- runs on plain PostgreSQL (tests, the browser demo).
-- =============================================================================

DO $$
DECLARE
    t text;
BEGIN
    FOREACH t IN ARRAY ARRAY[
        'source_type', 'geography', 'lifecycle_module', 'gwp_indicator',
        'material_category', 'material', 'manufacturer', 'product',
        'data_source', 'source_document',
        'carbon_coefficient', 'carbon_coefficient_module'
    ]
    LOOP
        EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
        EXECUTE format('CREATE POLICY "Public read access" ON %I FOR SELECT USING (true)', t);
    END LOOP;
END
$$;

-- Defence in depth on Supabase: also remove the write privileges that Supabase
-- grants to its API roles by default. Skipped where those roles do not exist.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon')
       AND EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
        REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON ALL TABLES IN SCHEMA public FROM anon, authenticated;
    END IF;
END
$$;
