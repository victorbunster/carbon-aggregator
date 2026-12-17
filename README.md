# Carbon Aggregator

An open-source registry of **embodied carbon coefficients for Australian construction materials**.

Carbon Aggregator collects Global Warming Potential (GWP) figures for construction materials and products from several sources. It keeps each figure separate, together with its provenance, and puts them in one consistent structure. The aggregator focuses on **process-based LCA** data: product EPDs, manufacturer PCFs, the NABERS national emission factors, AusLCI and generic (custom) factors. Other applications, such as architectural carbon calculators and BIM tools, can then use the data programmatically.

> **Project status: ingestion (Stage 6).** The registry is a Supabase (PostgreSQL) database built entirely from SQL migrations. It chooses a coefficient for a project with documented, explainable rules, and serves everything through a read-only, versioned REST API, with each value's source terms and attribution. The data sources have been reviewed and classified, and the first real dataset holds 229 coefficients from NABERS, AusLCI, 15 EPDs and 10 PCFs. The demo runs on this real dataset. A Python ingestion framework imports new data from each source into a private staging area, where a maintainer reviews it and approves its publication.

**▶ [Try the interactive demo](https://victorbunster.github.io/carbon-aggregator/demo/)**. It builds the database from the real migrations and the real dataset, in PostgreSQL running inside your browser. You can set a project's location and date, see which dataset the selection engine picks and why, choose a specific product instead, try a simple carbon calculator and run SQL queries. Nothing needs to be installed.

---

## Why

Embodied carbon data for Australian construction is spread across EPD libraries, manufacturer carbon footprints, NABERS, AusLCI and international databases. Each source uses its own units, indicators, life-cycle boundaries and versioning. Carbon Aggregator aims to:

- bring these sources together in one queryable registry
- keep every value **traceable to the exact document, version and record** it came from
- normalise units so that values for the same material can be compared directly
- prefer **Australian-specific data**, and use international generic data only as a fallback

## Scope

| | |
|---|---|
| **Geography** | Australia only |
| **Subject** | Construction materials and products |
| **Indicator** | Global Warming Potential (GWP) |
| **Units** | kgCO2e per kg, m³ or m², depending on the material |
| **Sources (priority order)** | 1. EPDs · 2. PCFs · 3. NABERS · 4. AusLCI · 5. custom (fallback only) |

## Repository layout

```
carbon_aggregator/
├── admin/
│   └── index.html             Maintainer console (static page; Supabase Auth sign-in)
├── demo/
│   └── index.html             Interactive demo (GitHub Pages; PostgreSQL via PGlite)
├── docs/
│   ├── data-model.md          Data model: entities, relationships, JSON examples,
│                              sample dataset, assumptions and limitations
│   ├── selection-rules.md     How one coefficient is chosen, with worked examples
│   ├── api.md                 REST API reference, curl and JavaScript examples
│   ├── production.md          How the production database is built (real data only)
│   ├── ingestion.md           Importing data: connectors, review and approval
│   ├── administration.md      Maintainers, corrections, history, monitoring and alerts
│   ├── licensing/
│   │   └── source-register.md   Terms and classification of every data source
│   └── prompts/               Implementation briefs for roadmap stages 3-7
├── ingestion/                 Import framework (python -m ingestion; see docs/ingestion.md)
│   ├── connectors/            One connector per source
│   └── mappings/              Source names → registry materials
├── real_data/
│   ├── registry.json          The curated real dataset, with its verification record
│   └── README.md              Rules for adding real values
├── sample_data/
│   ├── sample_registry.json   24 illustrative coefficient records as JSON (generated)
│   └── coefficients_flat.csv  The same 24 records, one flat row each (generated)
├── scripts/
│   ├── generate_sample_data.py  Source of truth for the sample data and seed
│   ├── build_real_data_sql.py   Builds the real-data import from real_data/registry.json
│   ├── verify_nabers_nmef.py    Checks the NABERS records against the NABERS file
│   ├── verify_auslci_spreadsheet.py  Checks the AusLCI records against the AusLCI spreadsheet
│   ├── verify_epds.py           Checks the EPD records against the EPD PDFs
│   ├── verify_pcfs.py           Checks the PCF records against the Rebuilt PCF reports
│   └── verify_auslci_browse.py  Checks the remaining AusLCI records against the AusLCI website
├── supabase/                  The database (see supabase/README.md)
│   ├── config.toml            Supabase CLI settings (exposes the api_v1 schema)
│   ├── migrations/            Schema, reference data, read-only access, selection
│                              engine, api_v1, publication rules, ingestion staging (SQL)
│   ├── seed.sql               Imports sample_registry.json (generated; development)
│   ├── real_data.sql          Imports real_data/registry.json (generated; production)
│   └── examples/queries.sql   Material and dataset retrieval examples
├── tests/
│   ├── registry_checks.py     Integrity checks shared by both datasets (no database)
│   ├── check_sample_data.py   Checks on the sample data
│   ├── check_real_data.py     Checks on the real data: licences, verification
│   ├── db_tests.sql           Database tests: data, constraints, access (PostgreSQL)
│   ├── selection_tests.sql    Selection engine and API function tests (PostgreSQL)
│   ├── publication_tests.sql  Withheld values, attribution (PostgreSQL)
│   ├── real_data_tests.sql    The production build with the real dataset (PostgreSQL)
│   ├── api_tests.py           REST API tests over HTTP (needs running Supabase)
│   └── ingestion/             Ingestion tests: offline fixtures, and staging on a throwaway database
└── .github/workflows/
    └── tests.yml              Runs all checks on every push and pull request
```

## Data model at a glance

```mermaid
classDiagram
    direction LR
    class material_category {
        id
        parent_id
        name
    }
    class material {
        id
        name
        functional_unit
    }
    class manufacturer {
        name
        abn
    }
    class product {
        name
        product_code
    }
    class carbon_coefficient {
        gwp_value
        unit
        gwp_indicator
        geography_code
        declared_value
        data_specificity
    }
    class carbon_coefficient_module {
        module_code
    }
    class source_document {
        external_id
        version
        publication_date
        valid_until
        url
    }
    class data_source {
        source_type
        licence
        redistribution
    }
    material_category "1" --> "*" material
    material "1" --> "*" product
    manufacturer "1" --> "*" product
    material "1" --> "*" carbon_coefficient
    product "0..1" --> "*" carbon_coefficient
    data_source "1" --> "*" source_document
    source_document "1" --> "*" carbon_coefficient
    carbon_coefficient "1" --> "1..*" carbon_coefficient_module
```

Each box lists the table's key fields. The numbers on each arrow show how many records connect (`*` means many, `0..1` means optional). All fields are in the [schema migration](supabase/migrations/20261217000000_create_registry_schema.sql).

The model keeps three things apart:

- **Material.** A stable, generic identity, such as `concrete-ready-mix-32mpa`, that calculators and BIM objects map to. Each material has one functional unit.
- **Carbon coefficient.** One GWP figure for one indicator and one set of life-cycle modules. A material can have any number of coefficients, from different sources, products and geographies.
- **Source document.** The specific, versioned publication a coefficient came from, such as an EPD, a PCF report or a database release, with its identifier, URL, publication date and validity period.

Each coefficient stores the value **exactly as the source declared it** and also the **normalised value** in the material's unit. A database constraint keeps the two consistent. Fields that only one source uses are kept verbatim in a JSON column.

The tables store every dataset and choose none. Choosing one coefficient for a project is the job of the **selection engine**, a set of read-only functions: it keeps only datasets compatible with the project (indicator, life-cycle modules, validity date, location), then prefers the most local data, then the source priority order, then the most conservative value. A designer can choose a specific product (EPD or PCF) instead. Every result says why. See **[docs/selection-rules.md](docs/selection-rules.md)**.

## API

The public API is a versioned schema, `api_v1`, served read-only over REST by Supabase with the project's public key. Full reference: **[docs/api.md](docs/api.md)**.

| Endpoint | REST URL |
|---|---|
| `GET /materials` | `/rest/v1/rpc/search_materials?q=&category=&functional_unit=` |
| `GET /materials/{id}/datasets` | `/rest/v1/rpc/material_datasets?material_id={id}` |
| `GET /materials/{id}/products` | `/rest/v1/rpc/material_products?material_id={id}&location=AU-VIC` |
| `GET /materials/{id}/factor` | `/rest/v1/rpc/material_factor?material_id={id}&location=AU-VIC` |

```sh
curl "$SUPABASE_URL/rest/v1/rpc/material_factor?material_id=concrete-ready-mix-32mpa&location=AU-VIC" \
  -H "apikey: $SUPABASE_ANON_KEY"
```

```js
const registry = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, { db: { schema: "api_v1" } });
const { data } = await registry.rpc("material_factor", { material_id: "concrete-ready-mix-32mpa", location: "AU-VIC" }, { get: true });
// data.selected.gwp_value, data.selected.gwp_unit, data.reason.summary
```

See **[docs/data-model.md](docs/data-model.md)** for the full design.

## Quick start

Full instructions, including setting up a hosted Supabase project, are in **[supabase/README.md](supabase/README.md)**.

**With the Supabase CLI** (needs Docker). Run from the repository root:

```sh
supabase start       # applies supabase/migrations/ and loads supabase/seed.sql
supabase db reset    # rebuilds the database from the repository at any time
```

**With plain PostgreSQL 15 or later:**

```sh
createdb carbon_aggregator
for f in supabase/migrations/*.sql supabase/seed.sql; do
  psql -d carbon_aggregator -v ON_ERROR_STOP=1 -q --single-transaction -f "$f"
done
```

With Supabase running, the API is at `http://127.0.0.1:54321/rest/v1/` (the keys are printed by `supabase start`). In SQL, the selected coefficient for every material on a Victorian project:

```sql
SELECT m.id, f -> 'selected' ->> 'gwp_value' AS gwp_value, f -> 'reason' ->> 'summary' AS reason
FROM material m, api_v1.material_factor(m.id, location => 'AU-VIC') f;
```

To list every dataset with its provenance:

```sql
SELECT coefficient_id, material_name, gwp_value, gwp_unit, gwp_indicator,
       modules, geography_code, source_type, source_identifier, dataset_version
FROM v_coefficient
ORDER BY material_id, coefficient_id;
```

More examples are in [supabase/examples/queries.sql](supabase/examples/queries.sql).

## Data and licensing

Carbon Aggregator is an **aggregator**: it compiles the values of publicly available EPDs, PCFs, the NABERS emission factors and AusLCI, with full provenance and a link to each source document. It does not host or redistribute the documents. Each value keeps its publisher's terms: every dataset returns the source's licence summary, attribution text and `source_url`, and **tools that connect to the aggregator are responsible for following those terms in their own use of the values**.

The **[source register](docs/licensing/source-register.md)** records each source's terms and classifies it as `allowed`, `restricted` or `unknown`. All of them (EPDs, PCFs, NABERS, AusLCI and the generic factors) are `allowed`. For a source that is not `allowed` (for example a manufacturer that asks for its values not to be served), the API lists the dataset with its provenance but withholds the value (`value_withheld`), and the selection engine never selects it.

The curated **real dataset** ([real_data/](real_data/README.md)) receives values transcribed from these sources, each checked twice against its source. Production is built from the migrations and the real dataset only ([docs/production.md](docs/production.md)).

## Sample data

The sample dataset has 15 materials and 24 coefficients, drawn from all five source types: 12 EPD, 2 PCF, 4 NABERS, 4 AusLCI and 2 custom. It includes the cases the selection rules must handle: several product EPDs for one material, state-only data, an expired EPD, international fallbacks, different indicators and an end-of-life (C1–C4) value. Two fictional PCF sources are marked `restricted` and `unknown`, so the demo and tests also show withheld values. The materials include concrete, cement, steel, aluminium, masonry, plasterboard, glass, insulation, timber and asphalt.

> ⚠️ **The sample data is illustrative only.** Manufacturers, products, EPD numbers, record identifiers and document URLs are **fictional**. GWP values only indicate typical Australian magnitudes. AusLCI and NABERS release versions are placeholders. **Do not use the sample data for design, procurement or reporting.**

## Known limitations

These are the main ones. The full list is in [docs/data-model.md §9](docs/data-model.md#9-limitations-and-risks).

- **Source terms travel with the data.** EPD, PCF, NABERS and AusLCI publishers set their own terms. The registry records them and returns them with every value; a connecting tool must follow them in its own use.
- **Indicators are not interchangeable.** EN 15804+A1 `GWP`, EN 15804+A2 `GWP-total` and ISO 14067 / LCI `GWP-GHG` treat biogenic carbon differently. The registry labels each value and does not convert between them.
- **The taxonomy is a starting point.** The material classification is a seed list. Uniclass, NATSPEC and IFC codes can be recorded per material (with the scheme version) and are returned by the API, but none are entered yet.

## Roadmap

- [x] **1. Data model.** A common structure for materials, carbon coefficients, sources and provenance ([docs/data-model.md](docs/data-model.md)).
- [x] **2. Database.** Supabase / PostgreSQL built from migrations, with an illustrative sample dataset, a read-only public API and automated tests ([supabase/](supabase/README.md)).
- [x] **3. Selection engine.** Apply the EPD → PCF → NABERS → AusLCI → custom priority order, with compatibility checks for GWP indicator, life-cycle modules, unit, validity date and geography. By default it picks the most conservative of equally ranked values; a designer can choose a specific product (EPD or PCF) instead. Every choice is explained ([docs/selection-rules.md](docs/selection-rules.md)).
- [x] **4. API.** A stable, versioned API for calculators and BIM tools: search materials, list all of a material's datasets and product options, and get the selected coefficient ([docs/api.md](docs/api.md)).
- [x] **5. Licensing and first real data.** Review and classification of each source ([register](docs/licensing/source-register.md)), publication rules enforced in the database and API, and a first real dataset: 46 NABERS national emission factors, 47 AusLCI construction processes, 15 EPDs from EPD Australasia and 10 Rebuilt PCFs (229 coefficients), each checked twice against the source ([real_data/](real_data/README.md)).
- [x] **6. Ingestion.** Python connectors (NABERS, AusLCI, EPD PDFs, Rebuilt PCFs, custom fallback) that write to a private staging area with validation, change detection and an approval step that publishes a run in one transaction; new document versions supersede old ones, never deleting them ([docs/ingestion.md](docs/ingestion.md)).
- [x] **7. Administration and maintenance.** Maintainer sign-in (Supabase Auth, no public sign-up) and a static maintainer console. Every change goes through logged database functions; corrections supersede and never overwrite; a public change history per dataset; weekly scheduled imports with a monitoring report and GitHub issue alerts; data-quality checks; and Uniclass, NATSPEC and IFC codes per material ([docs/administration.md](docs/administration.md)).

The implementation brief for each stage is in [docs/prompts/](docs/prompts/).

## Development

### Changing the schema or reference data

Add a new migration: `supabase migration new <short_description>`. Do not edit a migration that has already been applied. See [supabase/README.md](supabase/README.md#changing-the-database).

### Changing sample data

`supabase/seed.sql` and everything in `sample_data/` are generated. Do not edit them by hand. Instead, edit the definitions in `scripts/generate_sample_data.py`, then regenerate:

```sh
python scripts/generate_sample_data.py
```

Commit the script and the regenerated files together. CI fails if they don't match.

### Running the tests

The integrity checks need only Python:

```sh
python tests/check_sample_data.py
python tests/check_real_data.py
```

The database tests need a database built from the migrations and seed (see Quick start). `db_tests.sql` checks the imported data, row-level security, duplicate and invalid records that must be rejected, and, on Supabase, that the public API role can read `api_v1` but nothing else. `selection_tests.sql` checks every compatibility check and ranking step, designer's choices, errors and the API functions. `publication_tests.sql` checks that values from sources not classified `allowed` are withheld and never selected, and that attribution is returned. All three roll back their own changes. `real_data_tests.sql` runs instead on a production-like database built from the migrations and `supabase/real_data.sql`.

```sh
psql -d carbon_aggregator -v ON_ERROR_STOP=1 -q -f tests/db_tests.sql
psql -d carbon_aggregator -v ON_ERROR_STOP=1 -q -f tests/selection_tests.sql
psql -d carbon_aggregator -v ON_ERROR_STOP=1 -q -f tests/publication_tests.sql
psql -d production_check -v ON_ERROR_STOP=1 -q -f tests/real_data_tests.sql   # migrations + real_data.sql
# on local Supabase, use postgresql://postgres:postgres@127.0.0.1:54322/postgres as the database
```

The ingestion tests run offline on synthetic fixtures. With `INGESTION_DB_TESTS=1` they also stage, approve and re-import runs on a database you name; they change it, so use a throwaway copy built from the migrations and `real_data.sql`:

```sh
python -m unittest discover -s tests/ingestion
INGESTION_DB_TESTS=1 DATABASE_URL=postgresql://localhost/ingestion_check python -m unittest discover -s tests/ingestion
```

The REST API tests need a running Supabase (`supabase start`) and its anon key:

```sh
SUPABASE_URL=http://127.0.0.1:54321 SUPABASE_ANON_KEY=<anon key> python tests/api_tests.py
```

GitHub Actions runs all of these on every push and pull request (`.github/workflows/tests.yml`): the SQL tests on plain PostgreSQL 17, and everything, including the HTTP tests, on the full Supabase stack. It also checks that the generated files are up to date, checks the real dataset, builds a production-like database from the migrations and the real dataset, and runs the ingestion tests (offline, and on a throwaway copy of that database).

## Contributing

The project is at an early stage. Feedback on the data model, the selection rules and the API is the most useful contribution right now. Please open an issue to discuss changes to entities, fields, selection rules or endpoints.

## Licence

The project uses two licences:

| What | Licence |
|---|---|
| Code: the SQL in `supabase/` (except the sample data in `seed.sql`), scripts, tests, the `ingestion/` package and its mapping files, and any future application or API code | [MIT](LICENSE) |
| Documentation and the project's own data: `docs/`, `sample_data/`, the sample data in `supabase/seed.sql`, the registry's curation and custom factors (including `ingestion/custom/`), and the READMEs | [CC BY 4.0](LICENSE-CC-BY-4.0) |

Copyright © 2026 Victor Bunster.

These licences cover only this project's own work. **Third-party values keep their own terms:** data taken from EPDs, PCFs, NABERS, AusLCI and anything a custom factor is derived from stays under the terms of its original publisher, which may restrict redistribution. The registry publishes such values only where those terms allow it, as recorded in the [source register](docs/licensing/source-register.md), and shows any attribution they require.
