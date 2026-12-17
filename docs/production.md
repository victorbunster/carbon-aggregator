# Production setup

The registry runs in two kinds of environment, built from the same migrations but with different data:

| Environment | Built from | Data | Used for |
|---|---|---|---|
| Development, CI | `supabase/migrations/` + `supabase/seed.sql` | Illustrative sample data (fictional) | Local work and tests |
| Production, demo | `supabase/migrations/` + `supabase/real_data.sql` | The curated real dataset ([real_data/](../real_data/README.md)) | The public registry and API, and the [browser demo](https://victorbunster.github.io/carbon-aggregator/demo/) |

**The sample seed never goes into production, and the real dataset never goes into a database holding sample data.** `supabase/real_data.sql` refuses to run on a database that contains the sample, and CI checks both builds.

> **Current state (17 December 2026):** the real dataset holds 229 coefficients for 61 materials: 46 NABERS v2026.3 default factors (`GWP-GHG`), 47 AusLCI V48 processes, each as `GWP-GHG`, `GWP-total` and `GWP-fossil`, 16 products from 15 EPD Australasia EPDs, each as `GWP-GHG` and `GWP-total`, and 10 Rebuilt PCFs (`GWP-fossil`) ([real_data/](../real_data/README.md)).

## Build a hosted production project

You need the [Supabase CLI](https://supabase.com/docs/guides/local-development/cli/getting-started) and `psql`.

1. **Create the project** at [supabase.com/dashboard](https://supabase.com/dashboard), in the Sydney region (`ap-southeast-2`). Use a strong database password and keep it out of the repository. Note the **project ref**.

2. **Apply the migrations** from a clean checkout of `main`:

   ```sh
   supabase login
   supabase link --project-ref <project-ref>
   supabase db push              # applies supabase/migrations/ only
   ```

   Do **not** pass `--include-seed`: that would load the sample data.

3. **Load the real dataset**, using the connection string from the dashboard (**Connect** → connection string, session mode):

   ```sh
   python scripts/build_real_data_sql.py        # should leave the file unchanged
   python tests/check_real_data.py               # must pass
   psql "<connection string>" -v ON_ERROR_STOP=1 --single-transaction -f supabase/real_data.sql
   ```

   The file loads into an empty registry. To change data later, use the ingestion pipeline ([ingestion.md](ingestion.md)) or a migration: do not reload the file on top of existing data.

4. **Configure the API** under **Project Settings → Data API** (the hosted project does not read `supabase/config.toml`):
   - **Exposed schemas:** `api_v1` only.
   - **Max rows:** 1000.

5. **Check it.** Run the API tests' read-only checks of access and publication against the project with its public key, and confirm that no value from a non-allowed source is visible:

   ```sh
   psql "<connection string>" -At -c \
     "SELECT count(*) FROM api_v1.datasets WHERE NOT value_withheld AND redistribution <> 'allowed'"   # must be 0
   ```

   (`tests/api_tests.py` expects the sample data, so run it against a development project, not production.)

6. **Lock it down.**
   - Share only the project URL and the **anon / publishable** key. Never publish the `service_role` / secret key or the database password.
   - Keep Supabase's daily backups on; enable point-in-time recovery if available on the plan.
   - Review the dashboard's security advisor. The "security definer view" and "security definer function" warnings for `api_v1` are expected ([api.md](api.md#setting-up-the-api)).

## Updating production

| Change | How |
|---|---|
| Schema, API or selection rules | New migration in `supabase/migrations/`, tested in CI, then `supabase db push` |
| A source is reclassified | Update the [source register](licensing/source-register.md) and `real_data/registry.json`, then apply the change to production with a migration (`UPDATE data_source SET redistribution = 'allowed', licence = '…', attribution = '…' WHERE id = '…'`) |
| New or updated values from a source | Run its connector against production, review the staged run and approve it ([ingestion.md](ingestion.md)): `python -m ingestion run <source> …`, then `python -m ingestion approve <run> --by "<name>"`. Publication happens in one transaction and is recorded with the reviewer. |
| Values curated by hand | Add them to `ingestion/custom/coefficients.json` and import them with the `custom` connector, or (for the original dataset) to `real_data/registry.json` with their verification record |

Values from a source become visible in the API as soon as its `redistribution` is `allowed`, and are withheld again as soon as it is not, so reclassification is the single switch for publication.
