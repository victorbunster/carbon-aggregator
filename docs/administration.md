# Administration and maintenance

This guide is for the registry's maintainers. It covers:

- signing in and adding a maintainer;
- reviewing imports, correcting and withdrawing datasets;
- the change history;
- scheduled imports, monitoring and alerts;
- data-quality reports;
- classification codes.

Everything runs on Supabase and PostgreSQL. There is no separate backend. The SQL is in two migrations:

- [`20261217000800_add_maintainer_access_and_history.sql`](../supabase/migrations/20261217000800_add_maintainer_access_and_history.sql)
- [`20261217000900_add_admin_workflow.sql`](../supabase/migrations/20261217000900_add_admin_workflow.sql)

## Principles

- **Only maintainers can change anything.** Maintainers are listed in `admin.maintainer`. There is no public sign-up, no role other than maintainer, and the public API is read-only.
- **Every change goes through a database function, and every change is logged.** The function checks the maintainer and records who, what, when and why in `admin.change_log`. Triggers on the tables also log every insert and status change, so no path is missed. The log is append-only.
- **Published values are never overwritten or deleted.**
  - A correction is a new dataset that supersedes the old one, linked by `superseded_by` with a reason.
  - A withdrawal only changes the status to `withdrawn`, with a reason.
  - Triggers refuse anything else, even from the database owner.
  - Superseded and withdrawn datasets stay retrievable by id through the API. The selection engine uses active datasets only.
- **The service-role key is never used in a browser.** The maintainer console uses the public anon key and the maintainer's own session. The database functions decide what the session may do.

## Maintainer access

### How sign-in works

1. A maintainer opens the console ([`admin/index.html`](../admin/index.html)), enters an email address and receives a sign-in link (a Supabase Auth magic link).
2. Links are only sent to users who already exist in Supabase Auth: the page asks with `create_user: false`, and sign-up is disabled.
3. After sign-in, each call to the maintainer API (`admin_v1`) checks two things:
   - that the session's role is `authenticated`;
   - that its email is an **active** entry in `admin.maintainer`.
4. Anyone else gets `403`. An anonymous caller cannot reach `admin_v1` at all.

### Add a maintainer

The project owner does this. It takes two steps.

1. **Create the user in Supabase Auth.**
   - In the dashboard, go to Authentication > Users > Add user > Send invitation, or create the user with "Auto confirm".
   - Keep "Allow new users to sign up" turned **off** (Authentication > Sign In / Providers).
2. **Put them on the maintainer list.** In the SQL editor, or with `psql` as the database owner, run:

   ```sql
   SELECT admin.add_maintainer('person@example.org', 'Full Name');
   ```

   The name is what the public change history shows. The email is never shown publicly.

To remove a maintainer:

```sql
SELECT admin.remove_maintainer('person@example.org', 'reason');
```

They lose access at once, and their past actions stay attributed to them. You can also delete or ban the Auth user in the dashboard.

Both operations are logged. To list the maintainers:

```sql
SELECT * FROM admin.maintainer;
```

### Set up a project

On a hosted project, apply these settings once. Local development gets them from [`supabase/config.toml`](../supabase/config.toml).

- **Data API > Exposed schemas:** `api_v1` and `admin_v1`. Nothing else.
- **Authentication > Sign In / Providers:** turn sign-ups off; keep Email enabled.
- **Authentication > URL Configuration:** add the console's address to the redirect URLs, for example `https://<user>.github.io/carbon-aggregator/admin/`.

## The maintainer console

[`admin/index.html`](../admin/index.html) is one static page with no dependencies. It can be served from GitHub Pages or opened from a local web server.

1. Enter the project URL and the **anon** (publishable) key. The page refuses a service-role key.
2. Then sign in.
3. The page talks to the REST API (`/rest/v1/rpc/*`, with the `admin_v1` profile) and to Supabase Auth.
4. The session token is kept in the tab's session storage, and the URL fragment is cleared after sign-in.

| Tab | What it does |
|---|---|
| Overview | The monitoring report: failed imports, imports awaiting review, expired and expiring documents, last successful import per source |
| Imports | Every run. Open a run to see its records, validation errors and changes, then match, exclude, approve or reject |
| Matching queue | Staged records with no material: match each to an existing material |
| Datasets | Open a dataset by id, or list a material's datasets. Correct, withdraw or record the registry check. Shows the full history |
| Documents | Correct a document's metadata (old and new values are logged), or withdraw all its datasets |
| Data quality | The data-quality issues (see below), filterable by check |
| Classification | Uniclass, NATSPEC and IFC codes per material |
| Change log | The latest changes, with who, what, when and why |

The same actions are available from SQL (functions in `admin` and `ingestion`) and partly from the command line (`python -m ingestion …`). Both are logged the same way.

## Maintainer workflow

### Review an import

Imports are staged by the CLI or the scheduled workflow, and never published automatically. For each staged run:

1. **Open the run.**
   - Records are `new`, `changed`, `unchanged`, `unmatched` (no material), `rejected` (validation errors or excluded) or `retired`.
   - `retired` means the published record was withdrawn or superseded by a maintainer, and an import will not bring it back.
2. **Match** each unmatched record to an existing material, or **exclude** it with a reason. Materials are never created by a review.
3. **Check** every value flagged *review* against its source document. These are values extracted from a PDF or entered by hand.
4. **Approve** (confirming the check) or **reject** (a reason is required). Approval publishes the run in one transaction:
   - new records are inserted;
   - a **changed** value becomes a new dataset that supersedes the published one;
   - a new document version supersedes the earlier versions of its series, each old dataset linked to its replacement.

   Approval also records the registry check for each published record:
   - `match`: values checked one by one before approval;
   - `approved`: a structured import approved as a run.

From the command line, the same steps are:

```
python -m ingestion show <run>
python -m ingestion match <record> <material> --by "Name"
python -m ingestion exclude <record> --by "Name" --reason "..."
python -m ingestion approve <run> --by "Name" [--reviewed] [--note "..."]
python -m ingestion reject <run> --by "Name" --note "..."
```

### Correct a dataset

Open the dataset, change the fields that are wrong, give a reason, and publish the correction. The console and `admin_v1.correct_dataset` then:

- create a new dataset with a new id and the corrected fields;
- recompute the normalised value from the declared value, quantity and normalisation factor;
- keep the same source record, document and GWP indicator (the natural key cannot change);
- mark the old dataset `superseded`, with `superseded_by` pointing to the new one and the reason;
- record the correction as entered and not yet checked. A **second maintainer** checks it against the source and records the check; the maintainer who made the correction cannot check it.

Fields that can be corrected:

| Group | Fields |
|---|---|
| Material and product | `material_id`, `product_id` |
| Values and units | `declared_value`, `declared_value_unit`, `declared_quantity`, `declared_unit`, `unit`, `normalisation_factor`, `normalisation_note` |
| Scope | `geography_code`, `characterisation_method`, `system_boundary`, `data_specificity`, `modules` |
| Source reference | `source_record_name`, `source_url`, `source_attributes` |

A superseded dataset cannot be corrected again: correct its active successor.

### Withdraw

- **One dataset:** give a reason (for example, "Replaced by a product EPD", or "Value not in the cited table"). The dataset stays retrievable by id with `status: withdrawn`, the reason and the date. It is never selected again.
- **A document:** this withdraws all its active datasets, for example when an EPD is withdrawn by its programme operator.

### Correct document metadata

Title, standard, PCR, third-party verification, publication date, validity dates, URL and notes can be corrected with a reason. The change log keeps the old and the new value of each field. The identity of a document (data source, external id, version) cannot change: a new version is a new document, imported as such.

## Change history

Every coefficient and document has a complete history. Each event records the date, the person and the reason:

- created, imported, corrected, superseded, withdrawn;
- verified;
- document updates.

- **Public:** `GET /rest/v1/rpc/dataset_history?coefficient_id=<id>` returns the dataset's events, its document's events and the correction that replaced it. Maintainers appear by name, and emails are never shown. See [api.md](api.md#dataset-history).
- **Maintainers:** `admin_v1.recent_changes` and the Change log tab cover everything, including run approvals, rejections, exclusions, material matches, classification changes and maintainer changes.

`/datasets` (additive fields) shows a dataset's current state:

| Field | Meaning |
|---|---|
| `superseded_by` | the dataset that replaces this one |
| `status_reason` | why it was superseded or withdrawn |
| `status_changed_at` | when its status changed |
| `registry_checked_by`, `registry_checked_on`, `registry_check_result` | the registry's own transcription check |

The registry's own check is separate from `third_party_verified`, which is the source's verification (for example, an EPD's independent verifier). A dataset can be third-party verified by its publisher and still not yet checked by the registry, or the other way round.

The records of the real dataset carry the two-pass check from [real_data/registry.json](../real_data/registry.json). Their history starts with an `imported` event from the curated dataset.

## Scheduled imports, monitoring and alerts

[`.github/workflows/monitoring.yml`](../.github/workflows/monitoring.yml) runs weekly (Sunday 20:17 UTC, Monday morning in Australia), or by hand from the Actions tab. It runs these imports:

| Source | Command | Notes |
|---|---|---|
| NABERS | `python -m ingestion run nabers --latest` | Reads the official publication page and downloads the newest release it links to. An unchanged file is recognised by its hash |
| Rebuilt PCFs | `python -m ingestion run rebuilt-pcf --mapped` | Fetches each report in `mappings/rebuilt_pcf.json` to detect revisions. It does not crawl the marketplace |

- AusLCI and EPD Australasia are not fetched automatically:
  - AusLCI downloads need a signed-in account;
  - EPD Australasia's terms do not allow automated retrieval.

  A maintainer imports them by hand ([ingestion.md](ingestion.md)).
- **The workflow never approves or publishes.** It either dry-runs the imports or stages them for review.

Configure it under Settings > Secrets and variables > Actions:

| Name | Kind | Value |
|---|---|---|
| `REGISTRY_DATABASE_URL` | secret | Connection string of the registry database (Supabase: Project Settings > Database > Connection string). Without it, the workflow does nothing |
| `REGISTRY_IMPORT_MODE` | variable | `stage` to stage new and changed records for review. Unset or anything else: dry run (validate and classify, then roll back) |

Credentials live only in repository secrets, never in the repository.

### The monitoring report

`python -m ingestion monitor [--days 90]` prints the report as Markdown; add `--json` before `monitor` for JSON, and `--fail-on-alert` to exit with status 3 when something needs attention. In SQL, the report is `admin.monitoring_report(days)`. It covers:

| Section | Source | Meaning |
|---|---|---|
| Imports by source | `admin.import_status` | Last run, last successful run, last approval and last failure per data source, and the runs awaiting review |
| Failed imports | `admin.failed_runs` | Failed runs not yet followed by a successful run of the same source |
| Awaiting review | `admin.pending_reviews` | Staged runs, with their new, changed and unmatched counts |
| Documents expired or expiring | `admin.document_expiry(days)` | Documents with active datasets whose validity ended, or ends within the window (90 days by default) |
| Data quality | `admin.quality_issues` | Issue counts per check |

### Alerts

After each scheduled run, the workflow updates a GitHub issue labelled `registry-monitoring`:

- If anything needs attention (failed imports, imports awaiting review, expired or expiring documents, or a failed import step in a dry run), it opens the issue, or updates it and adds a comment so watchers are notified.
- When nothing needs attention, it closes the issue with a final report.
- Each run's report is also in the workflow's summary.

To be notified, watch the repository's issues or subscribe to the label. A workflow that fails outright, for example because the database is unreachable, is reported by GitHub's own failed-workflow notification.

### Responding to alerts

| Alert | What to do |
|---|---|
| Failed import | Read the error, fix the cause (a changed file layout needs a connector change), then run the import again |
| Awaiting review | Review the run (above) |
| Expiring document | Look for a new version from the publisher and import it. Approving it supersedes the old version |
| Expired document still in use | Import the new version, or withdraw the document's datasets if none is coming. Expired EPDs are already excluded by the selection engine on the assessment date, so this is about keeping the registry current |

## Data quality

`admin.quality_issues` (the Data quality tab, `admin_v1.quality_issues`) has one row per issue:

| Check | Flags |
|---|---|
| `missing_url` | A document in use with no URL |
| `missing_publication_date`, `missing_validity`, `missing_standard`, `missing_pcr` | An EPD or PCF document in use without that metadata |
| `expired_active` | An expired document with active datasets |
| `outlier` | An active value more than 3× above or below the median of the active datasets for the same material, unit, GWP indicator and modules (at least 3 datasets) |
| `unverified` | An active dataset with no registry check recorded (for example, a correction waiting for a second maintainer) |

The source record id cannot be missing, because the schema requires it.

An outlier is not necessarily wrong. Check it against its source. If it is right, leave it (product EPDs legitimately vary); if it is wrong, correct it.

## Classification codes

`public.material_classification` maps registry materials to external classification codes. Each code has:

- a scheme: `Uniclass`, `NATSPEC` or `IFC`;
- the scheme version (for example, `Uniclass 2015 Pr v1.30` or `IFC4.3 ADD2`);
- the code and its title.

They appear in the API as the additive `classifications` field of `/materials`, and in the `/material_classifications` list. Maintainers set and remove codes in the Classification tab (`admin_v1.set_classification`, `admin_v1.remove_classification`), with a reason, and every change is logged.

The table starts empty. Codes should be entered from the official scheme tables, with the version they come from.

## Functions reference

| Area | `admin_v1` (REST, maintainers) | Underlying function |
|---|---|---|
| Identity | `whoami()` | `admin.current_maintainer()` |
| Monitoring | `overview(days)` | `admin.monitoring_report(days)` |
| Imports | `runs(outcome, max_rows)`, `run(run_id)`, `review_queue()` | `ingestion.summary` |
| Review | `match_record(record_id, material_id)`, `exclude_record(record_id, reason)` | `ingestion.set_material`, `ingestion.exclude_record` |
| Publication | `approve_run(run_id, note, values_reviewed)`, `reject_run(run_id, reason)` | `ingestion.approve`, `ingestion.reject` |
| Corrections | `correct_dataset(coefficient_id, changes, reason)` | `admin.correct_coefficient` |
| Withdrawal | `withdraw_dataset(coefficient_id, reason)`, `withdraw_document(document_id, reason)` | `admin.withdraw_coefficient`, `admin.withdraw_document` |
| Documents | `update_document(document_id, changes, reason)` | `admin.update_document` |
| Registry check | `verify_dataset(coefficient_id, checked_against, notes)` | `admin.verify_coefficient` |
| Quality | `quality_issues(check_name)` | `admin.quality_issues` |
| Classification | `set_classification(...)`, `remove_classification(...)` | `admin.set_classification`, `admin.remove_classification` |
| History | `recent_changes(max_rows)` | `admin.change_log` |

### Error codes

| Code | Meaning |
|---|---|
| `403` | Not a maintainer |
| `404` | Unknown record |
| `400` | Refused by the workflow (missing reason, wrong state, invalid field), with the reason in the message |

## Tests

| Suite | Covers | Runs on |
|---|---|---|
| [`tests/admin_tests.sql`](../tests/admin_tests.sql) | Permissions (anonymous users and non-maintainers cannot change anything), every admin function, corrections never overwrite, complete history, monitoring and quality views, classification codes | Plain PostgreSQL and Supabase |
| [`tests/admin_api_tests.py`](../tests/admin_api_tests.py) | The same over HTTP, with real Supabase Auth sessions: sign-up is closed, anonymous and non-maintainer calls are refused, and the maintainer workflow works | Supabase CI job |
| [`tests/real_data_tests.sql`](../tests/real_data_tests.sql) | The real dataset loads with its 229 registry checks and its import history | Production build |
