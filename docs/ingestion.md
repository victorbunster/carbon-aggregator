# Ingestion (stage 6)

The ingestion framework collects embodied carbon data from the sources cleared in the [licence review](licensing/source-register.md), maps it to the [data model](data-model.md), validates it and stages it in a private schema. **Nothing reaches the published tables until a maintainer approves a run.** Approval publishes the whole run in one transaction and records who approved it and when.

- Code: [`ingestion/`](../ingestion/), a Python package that uses only the standard library.
- Staging schema: [`supabase/migrations/20261217000700_create_ingestion_staging.sql`](../supabase/migrations/20261217000700_create_ingestion_staging.sql).
- Tests: [`tests/ingestion/`](../tests/ingestion/).

## Contents

- [How it works](#how-it-works)
- [Sources and access routes](#sources-and-access-routes)
- [Running an import](#running-an-import)
- [Review and approval](#review-and-approval)
- [Re-imports, changes and new versions](#re-imports-changes-and-new-versions)
- [Mapping and validation](#mapping-and-validation)
- [Staging schema](#staging-schema)
- [Adding a connector](#adding-a-connector)
- [Tests](#tests)
- [Limitations](#limitations)

## How it works

```
fetch ──> detect changes ──> extract ──> map ──> validate ──> stage ──> review ──> approve (publish)
 │          │                  │          │        │            │                    │
 │          file hash already  │          │        │            ingestion schema     one transaction:
 │          published? skip    │          │        │            (private)            manufacturer, product,
 official URL or local file    rows       material  units,                           document, coefficients,
 (client identified,           with       from the  indicator,                       supersede old versions
 robots.txt, rate limit)       locators   mapping   modules, …
```

Each connector handles one source. It does three things:

1. retrieves files from an official download or API, or reads files a maintainer supplied;
2. extracts records from each file;
3. maps each record to the registry's model.

Everything after that is shared ([`pipeline.py`](../ingestion/pipeline.py)): validation, change detection, staging, review and publication.

- **Errors are per record.** A bad row or an unreadable file is staged with its error and the rest of the run continues. A rejected record is never published.
- **Raw files are not stored.** Only the file's location (URL or file name), retrieval time, size and SHA-256 hash are recorded, in `ingestion.retrieved_file` and in the document's `source_attributes`.
- **Database access goes through `psql`.** No driver is needed. The connection comes from `DATABASE_URL`, or from the standard PostgreSQL variables (`PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD`, `PGDATABASE`). Credentials are never written to the repository.
- **PDF text comes from `pdftotext`** (Poppler or Xpdf). Set `PSQL` or `PDFTOTEXT` if a tool is not on the PATH.

## Sources and access routes

Each route follows the publisher's terms as recorded in the [source register](licensing/source-register.md). Nothing is scraped.

| Connector | Data source | How it gets the data | Review of values |
|---|---|---|---|
| `nabers` | `nabers-nmef` | The official spreadsheet: `--url` (the download link on the NABERS publication page) or `--file` | Not required (structured spreadsheet) |
| `auslci` | `auslci` | `--file` only. The spreadsheet needs a free AusLCI account, so a maintainer downloads it while signed in. The connector never signs in. | Not required (structured spreadsheet) |
| `epd-australasia` | `epd-australasia` | `--dir` or `--file`: EPD PDFs downloaded by a maintainer. EPD Australasia's terms (cl. 2.3.6) prohibit automated scripting on its website, so the connector never fetches from it. | **Always** (values extracted from PDFs) |
| `rebuilt-pcf` | `rebuilt` | `--dir` or `--file`, or `--report <id>`: fetches a named report from Rebuilt's published-report file host, one by one. Rebuilt publishes every verified PCF report (terms cl. 12). The marketplace is not crawled; report ids are chosen by a maintainer. | **Always** (values extracted from PDFs) |
| `custom` | `carbon-aggregator` | `--file`: a JSON file of maintainer-curated values ([`ingestion/custom/`](../ingestion/custom/README.md)) | **Always** (manual entries) |

**Structured EPD data is the preferred route.** The International EPD System's Downstream API serves EPDs as ILCD+EPD (structured data). It needs a formal request and approval. Once access is granted, an `epd-international` connector would read it the same way the spreadsheet connectors work, with the API key from an environment variable. The PDF connector is the prototype until then. EPD Australasia EPDs are registered with the International EPD System, so the same EPDs would come through the API.

**Every request identifies the client.** HTTP requests send the User-Agent `carbon-aggregator-ingestion/<version> (+https://github.com/victorbunster/carbon-aggregator)`. They honour the site's `robots.txt` and wait at least `INGESTION_MIN_INTERVAL` seconds (default 2) between requests to one host.

## Running an import

Point the environment at the database (a local copy or the production project), then run:

```
python -m ingestion run nabers --url "<official .xlsx link>"            # or --file <path>
python -m ingestion run auslci --file AusLCI_CF_V48_Construction.xlsx
python -m ingestion run epd-australasia --dir <folder of EPD PDFs>
python -m ingestion run rebuilt-pcf --report <report id> [--report ...]
python -m ingestion run custom --file ingestion/custom/coefficients.json
```

Options:

- `--dry-run` validates and classifies everything, prints the result, then rolls back. Nothing is recorded.
- `--force` extracts a file even if its hash shows it was already published. It is useful to re-check a file; unchanged records still create nothing.

The summary counts the run's records as follows:

| Status | Meaning |
|---|---|
| **new** | Its natural key is not published yet |
| **changed** | Published with different values. The fields that differ are listed. |
| **unchanged** | Published with the same values. Skipped. |
| **unmatched** | No confident material match. Waits in the review queue. |
| **rejected** | Failed validation. Its errors are listed. |
| **ignored** | A row the mapping deliberately skips |

A run with nothing new, changed, unmatched or rejected ends as `no_changes`; otherwise as `staged`.

Other commands:

```
python -m ingestion runs [--source nabers-nmef]     recent runs and their outcome
python -m ingestion show <run> [--all]              a run's records, changes and errors
python -m ingestion queue                           records waiting for a material
python -m ingestion match <record> <material> --by "<name>"
```

Add `--json` before the command for machine-readable output.

## Review and approval

```
python -m ingestion approve <run> --by "<name>" [--note "..."] [--reviewed]
python -m ingestion reject  <run> --by "<name>" [--note "..."]
python -m ingestion exclude <record> --by "<name>" --reason "..."
```

The same review can be done in the maintainer console ([administration.md](administration.md)). Every action is recorded in the change log.

Approval publishes a run's **new** and **changed** records in one transaction (`ingestion.approve`):

1. It classifies the run again, because the published data may have changed since staging.
2. It refuses the run if any record needs review (values extracted from a PDF, or manual entries) and `--reviewed` is not given. Check each such value against its source before confirming.
3. It finds or creates the manufacturer by (name, country), the product by (manufacturer, name), and the document by (data source, external id, version). It never creates a material.
4. It inserts new coefficients with their modules. A **changed** record becomes a new coefficient: the published one is kept, marked `superseded` and linked to it (`superseded_by`). Published values are never overwritten.
5. It marks the earlier versions' coefficients as superseded, each linked to the matching record of the new version (see below).
6. It records the registry check of each published record (`coefficient_verification`): `match` when the values needed review and the reviewer confirmed it, otherwise `approved` (approved as a run).
7. It records the reviewer, the time, the note and the counts on the run, and writes the change history.

If anything fails, the whole publication is rolled back and the run stays `staged`. Published data is never touched by a failed run.

Unmatched and rejected records stay in staging. To publish an unmatched record, give it a material with `match`, which re-classifies the run. Then approve. To leave a record out of a run, `exclude` it with a reason.

## Re-imports, changes and new versions

**Natural keys:**

- a document is identified by (data source, external id, version);
- a coefficient by (document, source record id, GWP indicator).

Each connector builds these keys exactly as the stage 5 transcriptions did. Some examples:

- `Sheet "Emission Factors database", row 10` for NABERS;
- `p. 14, row "GWP-total kg", A1-A3` for an EPD.

So re-importing the files the real dataset was built from finds every published record and creates nothing. This was checked on the original files: NABERS 46, AusLCI 129, EPDs 32 and PCFs 10, all `unchanged`.

| Situation | What happens |
|---|---|
| The same file again | Its hash matches a published document or an approved run, so it is skipped |
| Same version, corrected value | The record is `changed`; approval publishes it as a new coefficient that supersedes the published one, which is kept |
| A record a maintainer withdrew or superseded | The record is `retired`: an import does not bring it back. Correct the active successor instead |
| A new version of a document | A new document. Approval marks the active coefficients of the same series' earlier versions as `superseded`. They are never deleted, and stay queryable as history. |

**What a series is.** A series is `source_attributes.document_series` where it is set. Otherwise it is the external id, with any version suffix such as `:002` removed (the International EPD System form, `EPD-IES-0025330:002`). An older version never supersedes a newer one: publication dates are compared.

**Approving a new version supersedes the whole earlier version.** Any record of the new version still waiting in the review queue leaves a gap until it is matched and approved.

## Mapping and validation

**Materials** come from the mapping files in [`ingestion/mappings/`](../ingestion/mappings/). These were generated from the decisions recorded in the real dataset ([real_data/README.md](../real_data/README.md)):

| File | Maps |
|---|---|
| `nabers.json` | category name (`"<material type>: <category>"`) → material, plus the categories deliberately not imported |
| `auslci.json` | process name → material, plus the process types, categories and processes not imported |
| `epd_australasia.json` | registration number → products, materials, geography and the page locators of each value. It also has keyword rules for EPDs not yet mapped. |
| `rebuilt_pcf.json` | report id → product and material, keyword rules, and the reports excluded at stage 5 |

A record with no confident match is staged without a material and waits in the review queue. Materials are never created automatically.

**Values are kept as declared.** Each record keeps its declared value, unit, quantity and value unit. The normalised value is computed by the registry's rule:

`gwp_value = declared_value × (1000 if tCO2e) ÷ declared_quantity × normalisation_factor`

Source fields with no column of their own go into `source_attributes`, for example NABERS data-quality ratings, AusLCI biogenic values and PCF stage tables.

**Validation** ([`validate.py`](../ingestion/validate.py)) runs in Python, and the database repeats the key checks when it classifies and publishes. It checks:

- **Units:** the normalised unit equals the material's functional unit.
- **Indicator:** it is a registry indicator, labelled as published. GWP variants are never converted.
- **Modules, geography and boundary:** valid codes only.
- **Dates:** the validity end is not before the validity start or the publication date.
- **Provenance:** every document has an http(s) URL, a title and a retrieval time.
- **The normalisation rule** holds.
- **No duplicate keys** within a run.

The published tables' own constraints apply as well.

**Extraction method** is recorded on each record:

- `xlsx: column H`
- `pdf-text: mapped locator`, `pdf-text: series locator`, `pdf-text: heuristic (first value of the row)`
- `pdf-text: headline row`
- `manual entry`

The heuristic reads the first value of the first `GWP-total` or `GWP-GHG` result row with its unit. Tested on the 15 EPDs of the real dataset with the mapping hidden, it found 19 of 22 values. The misses were multi-product EPDs, where it picks the first product, and one table layout it does not read. That is why PDF values always need review.

## Staging schema

The schema `ingestion` is private. `PUBLIC` and the Supabase API roles (`anon`, `authenticated`) have no access, and a database test checks this.

| Table | Holds |
|---|---|
| `import_run` | Source, connector and version, options, start and end, outcome (`running`, `staged`, `no_changes`, `failed`, `approved`, `rejected`), counts, error, reviewer, review time and note |
| `retrieved_file` | Location, retrieval time, SHA-256, size and media type of each file a run retrieved, and whether it was skipped as already published |
| `staged_record` | Natural key, record name, material and how it was matched, extraction method, whether review is needed, the mapped document, coefficient, product and manufacturer (JSON), errors, change status and changed fields, and the published coefficient id |

| Function | Does |
|---|---|
| `stage(batch)` | Records a run from one JSON batch and classifies it. It refuses a data source that is not in the registry or not classified `allowed`. |
| `classify(run)` | Validates against the reference data and compares with the published data |
| `known_files(source)` | Hashes of files already published |
| `summary(run)` | The run and its records, as JSON |
| `set_material(record, material, by)` | Resolves a record from the review queue |
| `approve(run, by, note, reviewed)` | Publishes the run (above) |
| `reject(run, by, note)` | Closes the run without publishing |
| `record_failure(...)` | Records a run that failed before anything was staged |

Together with document versions and coefficient statuses, `import_run` and `retrieved_file` are the audit trail for imported data. They record which run, file hash and reviewer brought in each version.

## Adding a connector

1. Confirm the source is in the [source register](licensing/source-register.md), classified `allowed`, with a permitted access route. Add its `data_source` row to the real dataset if it is new.
2. Add `ingestion/connectors/<name>.py` with a `Connector` subclass:
   - `name` and `data_source_id`;
   - `add_arguments` (inputs; never credentials on the command line: read them from environment variables);
   - `retrieve` (if not the default `--file`/`--url`);
   - `extract`, which yields a `Record` or `Ignored` for each source row.
3. Build `source_record_id` so it is stable across re-imports: a row, a page and label, or an id from the source.
4. Put mapping decisions in `ingestion/mappings/<name>.json`, not in code.
5. Register the class in [`connectors/__init__.py`](../ingestion/connectors/__init__.py) and add fixture tests.

## Tests

```
python -m unittest discover -s tests/ingestion
```

- **[`test_connectors.py`](../tests/ingestion/test_connectors.py)** runs offline on synthetic fixtures. It covers:
  - normalisation, validation and the spreadsheet reader;
  - each connector, including unmapped and ignored rows, bad rows, a new EPD version and an unknown EPD;
  - per-file error isolation, skipping known files and duplicate keys;
  - `robots.txt` handling.
- **[`test_database.py`](../tests/ingestion/test_database.py)** runs only with `INGESTION_DB_TESTS=1`, against a throwaway database built from the migrations and `real_data.sql`. It changes that database. It covers:
  - staging, the review queue and approval;
  - re-import without duplicates;
  - a corrected value;
  - a new version superseding the old;
  - rejection, the review gate for PDF values, an atomic rollback and refused sources.

CI runs the offline tests in the `files` job, and the database tests in the `postgres` job on a fresh copy of the production build.

## Limitations

- **No structured EPD connector yet.** It needs Downstream API approval from the International EPD System.
- **PDF extraction is a prototype.** EPDs and PCFs not in the mapping are read heuristically and need a maintainer to check every value and supply the EPD's URL.
- **The AusLCI browse-table document** (`AUSLCI-EF`, 4 processes) has no connector. Those values can be replaced from the general V48 spreadsheet, which also needs an account.
- **Scheduled imports cover NABERS and Rebuilt only** (`run nabers --latest`, `run rebuilt-pcf --mapped`; [administration.md](administration.md#scheduled-imports-monitoring-and-alerts)). AusLCI and EPD Australasia are imported by hand.
