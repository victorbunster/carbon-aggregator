-- =============================================================================
-- Carbon Aggregator: let the API roles evaluate the publication rule
--
-- The view api_v1.datasets (20261217000500) calls
-- api_internal.withheld_reason() for every row. A function called inside a
-- view runs with the privileges of the user querying the view, not the view
-- owner, so the API roles (anon, authenticated) need USAGE on api_internal and
-- EXECUTE on this one function. Without them, GET /rest/v1/datasets fails with
-- "permission denied for function withheld_reason". The other api_internal
-- functions stay revoked; api_internal is not exposed by the Data API.
-- =============================================================================

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon')
       AND EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
        GRANT USAGE ON SCHEMA api_internal TO anon, authenticated;
        GRANT EXECUTE ON FUNCTION api_internal.withheld_reason(text) TO anon, authenticated;
    END IF;
END
$$;
