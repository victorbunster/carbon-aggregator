# Carbon Aggregator

An open-source registry of **embodied carbon coefficients for Australian construction materials**.

Carbon Aggregator collects Global Warming Potential (GWP) figures for construction materials and products from several sources. It keeps each figure separate, together with its provenance, and puts them in one consistent structure. Other applications, such as architectural carbon calculators and BIM tools, can then use the data programmatically.

> **Project status: database (Stage 2).** The data model is implemented as a Supabase (PostgreSQL) database, built entirely from SQL migrations and a seed of illustrative sample data. There is no application, custom API or ingestion pipeline yet.

**▶ [Try the interactive demo](https://victorbunster.github.io/carbon-aggregator/demo/)**. It builds the database from the real migrations and seed, in PostgreSQL running inside your browser. You can browse materials, compare sources, change the selection rule, try a simple carbon calculator and run SQL queries. Nothing needs to be installed.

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
├── demo/
│   └── index.html             Interactive demo (GitHub Pages; PostgreSQL via PGlite)
├── docs/
│   ├── data-model.md          Data model: entities, relationships, JSON examples,
│                              sample dataset, assumptions and limitations
│   └── prompts/               Implementation briefs for roadmap stages 3-7
├── sample_data/
│   ├── sample_registry.json   20 illustrative coefficient records as JSON (generated)
│   └── coefficients_flat.csv  The same 20 records, one flat row each (generated)
├── scripts/
│   └── generate_sample_data.py  Source of truth for the sample data and seed
├── supabase/                  The database (see supabase/README.md)
│   ├── config.toml            Supabase CLI settings
│   ├── migrations/            Schema, reference data, read-only access (SQL)
│   ├── seed.sql               Imports sample_registry.json (generated)
│   └── examples/queries.sql   Material and dataset retrieval examples
├── tests/
│   ├── check_sample_data.py   Integrity checks on the sample data (no database)
│   └── db_tests.sql           Database tests: data, constraints, access (PostgreSQL)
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

Choosing the "best" coefficient for a material is done with a query, not built into the schema. An example that applies the source priority order is in [docs/data-model.md §7](docs/data-model.md#7-selecting-a-coefficient-a-query-not-part-of-the-schema).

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

To list every dataset with its provenance:

```sql
SELECT coefficient_id, material_name, gwp_value, gwp_unit, gwp_indicator,
       modules, geography_code, source_type, source_identifier, dataset_version
FROM v_coefficient
ORDER BY material_id, coefficient_id;
```

More examples are in [supabase/examples/queries.sql](supabase/examples/queries.sql).

## Sample data

The sample dataset has 15 materials and 20 coefficients, drawn from all five source types: 9 EPD, 2 PCF, 3 NABERS, 4 AusLCI and 2 custom. The materials include concrete, cement, steel, aluminium, masonry, plasterboard, glass, insulation, timber and asphalt.

> ⚠️ **The sample data is illustrative only.** Manufacturers, products, EPD numbers, record identifiers and document URLs are **fictional**. GWP values only indicate typical Australian magnitudes. AusLCI and NABERS release versions are placeholders. **Do not use the sample data for design, procurement or reporting.**

## Known limitations

These are the main ones. The full list is in [docs/data-model.md §9](docs/data-model.md#9-limitations-and-risks).

- **Licensing.** AusLCI, NABERS and individual EPD and PCF owners set their own terms. Custom fallback values keep the terms of whatever they were derived from. Each data source records a `redistribution` flag, but every source's terms need legal review before any data is published.
- **Indicators are not interchangeable.** EN 15804+A1 `GWP`, EN 15804+A2 `GWP-total` and ISO 14067 / LCI `GWP-GHG` treat biogenic carbon differently. The registry labels each value and does not convert between them.
- **The taxonomy is a starting point.** The material classification is a seed list. Mappings to Uniclass, NATSPEC and IFC are planned.

## Roadmap

- [x] **1. Data model.** A common structure for materials, carbon coefficients, sources and provenance ([docs/data-model.md](docs/data-model.md)).
- [x] **2. Database.** Supabase / PostgreSQL built from migrations, with an illustrative sample dataset, a read-only public API and automated tests ([supabase/](supabase/README.md)).
- [ ] **3. Selection engine.** Apply the EPD → PCF → NABERS → AusLCI → custom priority order, with compatibility checks for GWP indicator, life-cycle modules, unit, validity date and geography. By default it picks the most conservative of equally ranked values; a designer can choose a specific product (EPD or PCF) instead. Every choice is explained.
- [ ] **4. API.** A stable, versioned API for calculators and BIM tools: search materials, list all of a material's datasets and product options, and get the selected coefficient.
- [ ] **5. Licensing and first real data.** Review the terms of each data source, publish values only where they allow it, and load a small, hand-checked real Australian dataset.
- [ ] **6. Ingestion.** Python connectors (NABERS, AusLCI, EPDs, PCFs, custom fallback) that write to a private staging area with validation, duplicate detection and an approval step before anything is published.
- [ ] **7. Administration and maintenance.** Maintainer sign-in, a simple review page, corrections that never overwrite history, scheduled imports with monitoring and expiry alerts, data-quality reports, and mappings to Uniclass, NATSPEC and IFC.

The implementation brief for each remaining stage is in [docs/prompts/](docs/prompts/).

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
```

The database tests need a database built from the migrations and seed (see Quick start). They check the imported data, the documented example selection query, row-level security, duplicate and invalid records that must be rejected, and, on Supabase, that the public API role can read but not write. The script rolls back its own changes.

```sh
psql -d carbon_aggregator -v ON_ERROR_STOP=1 -q -f tests/db_tests.sql
# on local Supabase:
psql postgresql://postgres:postgres@127.0.0.1:54322/postgres -v ON_ERROR_STOP=1 -q -f tests/db_tests.sql
```

GitHub Actions runs all of these on every push and pull request (`.github/workflows/tests.yml`), on plain PostgreSQL 17 and on the Supabase CLI. It also checks that the generated files are up to date.

## Contributing

The project is at an early stage. Feedback on the data model is the most useful contribution right now. Please open an issue to discuss changes to entities, fields or the source priority rules.

## Licence

The project uses two licences:

| What | Licence |
|---|---|
| Code: the SQL in `supabase/` (except the sample data in `seed.sql`), scripts, tests, and any future application, API or ingestion code | [MIT](LICENSE) |
| Documentation and data: `docs/`, `sample_data/`, the sample data in `supabase/seed.sql`, and the READMEs | [CC BY 4.0](LICENSE-CC-BY-4.0) |

Copyright © 2026 Victor Bunster.

These licences cover only this project's own work. Data taken from third-party sources (EPDs, PCFs, NABERS, AusLCI, and anything cited by custom fallback values) stays under the terms of its original publisher, which may restrict redistribution.
