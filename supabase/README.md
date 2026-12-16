# Carbon Aggregator database (Supabase)

This folder holds the registry's database: a Supabase project defined entirely by SQL migrations and a seed file. It implements the Stage 1 data model ([docs/data-model.md](../docs/data-model.md)). Every build of the database comes from these files, so it can be reproduced from the repository at any time.

```
supabase/
├── config.toml                 Supabase CLI settings (project id, Postgres 17, seed file)
├── migrations/
│   ├── 20261217000000_create_registry_schema.sql      tables, keys, constraints, indexes, view
│   ├── 20261217000100_insert_reference_data.sql       source types, geographies, modules, indicators
│   └── 20261217000200_enable_row_level_security.sql   public read-only access
├── seed.sql                    imports the Stage 1 JSON dataset (generated)
└── examples/
    └── queries.sql             material and dataset retrieval examples
```

> **The seed data is illustrative.** Manufacturers, products, document identifiers and URLs are fictional, and the GWP values only indicate typical Australian magnitudes. Do not use them for design or reporting.

---

## Database structure

The brief asks for three tables: materials, carbon datasets and sources. Each maps onto the tables of the approved Stage 1 model. No tables were added:

| Brief | Tables | What they hold |
|---|---|---|
| **Materials** | `material`, `material_category`, `product`, `manufacturer` | The generic material (the stable id a calculator or BIM tool maps to), its classification, and specific products and their makers |
| **Carbon datasets** | `carbon_coefficient`, `carbon_coefficient_module` | One GWP value per row, plus the life-cycle modules it covers |
| **Sources** | `data_source`, `source_document` | Who published a value (EPD programme, NABERS, AusLCI…) and the exact versioned document it came from |
| Reference | `source_type`, `geography`, `lifecycle_module`, `gwp_indicator` | Controlled lists used by the tables above |

```
material_category ──< material ──< product >── manufacturer
                         │            ┆ (optional)
                         └────< carbon_coefficient >──── source_document >── data_source >── source_type
                                  │        │    │
                                  │        │    └── gwp_indicator
                                  │        └─────── geography
                                  └──< carbon_coefficient_module >── lifecycle_module
```
`──<` means one-to-many.

A read-only view, `v_coefficient`, joins these tables into one flat row per dataset, with its material, product, manufacturer, source, version, validity and licence. It is the easiest thing to query, and the natural shape for an API.

### Requirements and how they are met

| Requirement | How |
|---|---|
| Multiple datasets per material | `carbon_coefficient.material_id` is a plain foreign key. A material can have any number of rows, from different sources, products, geographies and indicators. The seed has three for 32 MPa concrete. |
| Material identity separate from datasets | `material` holds only the identity and its functional unit. All values live in `carbon_coefficient`. |
| Preserve original source information | Each dataset keeps the value **as declared** (`declared_value`, `declared_value_unit`, `declared_quantity`, `declared_unit`) beside the normalised `gwp_value`. It also keeps `source_record_id` and `source_record_name`, the document's `external_id`, `version`, dates and `url`, and any other source fields verbatim in `source_attributes` (jsonb). |
| Australian geographic applicability | `geography` lists Australia (`AU`), its eight states and territories (`AU-NSW` … `AU-WA`), and the international codes `GLO` and `RoW`. `is_australian` is enforced to match the code. Every dataset has a `geography_code`. |
| No selection hierarchy | Nothing chooses a "best" value. The source preference order is stored as data (`source_type.priority_rank`) for a later stage, but no query, view or function uses it. |

### Keys and data types

- **Primary keys** are `text`. Materials and reference rows use readable, stable slugs such as `concrete-ready-mix-32mpa`, which act as public identifiers. Datasets and documents should use UUIDv7 strings when real data is loaded. The seed uses short ids such as `coef-0001`.
- **Numbers** (`declared_value`, `gwp_value`, factors) are `numeric`, so values are stored exactly as published, without floating-point rounding.
- **Dates** are `date`, and capture times are `timestamptz`. Source-specific extras are `jsonb`.
- **Composite foreign keys** enforce two rules of the model:
  - `(material_id, unit) → material(id, functional_unit)`: every dataset is normalised to its material's unit.
  - `(product_id, material_id) → product(id, material_id)`: a product's dataset is filed under that product's own material.

### Unique constraints (no duplicate records)

| Table | Unique on | Prevents |
|---|---|---|
| `carbon_coefficient` | `(source_document_id, source_record_id, gwp_indicator)` | The same value being imported twice from the same source |
| `source_document` | `(data_source_id, external_id, version)` | The same document version being stored twice. A new EPD version is a new row. |
| `material` | `lower(name)` | Two materials with the same name, in any letter case |
| `material_category` | `(parent_id, name)` | Two sibling categories with the same name |
| `product` | `(manufacturer_id, name)` | The same product listed twice for one manufacturer |
| `manufacturer` | `(name, country_code)`, `abn` | Duplicate companies |
| `data_source` | `name` | Duplicate publishers |
| `source_type` | `priority_rank` | Two source types with the same rank |

If one source record reports several module sets (for example A1–A3 and C1–C4 for the same product), give each its own `source_record_id`, such as `Table 5, N32, A1-A3`.

### Indexes

| Index | Speeds up |
|---|---|
| `ix_material_search` (GIN, full text on name and description) | Keyword search for materials |
| `ux_material_name` (unique, on `lower(name)`) | Finding a material by exact name |
| `ix_material_category`, `ix_material_category_parent` | Browsing the classification |
| `ix_coefficient_material`, `ix_coefficient_product` | All datasets for a material or a product |
| `ix_coefficient_geography`, `ix_coefficient_indicator` | Filtering datasets by geography or indicator |
| `uq_coefficient_source_record` (unique, leads with document) | All datasets from one source document |
| `ix_source_document_external_id` | Finding a document by EPD or report number |
| `ix_source_document_valid_until` | Finding current or expired documents |
| `ix_coefficient_module_code` | Datasets that cover a given life-cycle module |

Every foreign key has an index on its first column, which makes the joins and the foreign-key checks fast.

### Validation constraints

- **Allowed values:** `functional_unit` and `unit` must be `kg`, `m3` or `m2`. There are fixed lists for `system_boundary`, `data_specificity`, `status`, `redistribution` and `declared_value_unit`.
- **Consistency:** the normalised value must follow from the declared value (`ck_coefficient_normalisation`). A document's validity must not end before it starts. `is_australian` must match the geography code.
- **Formats:** material and category ids must be lowercase slugs. URLs must start with `http://` or `https://`. An ABN must be 11 digits. Life-cycle module and geography codes must follow their standards.
- **Required fields:** names, titles, versions, `source_record_id` and the characterisation method must not be blank. `declared_quantity` and `normalisation_factor` must be positive.
- **`updated_at`** is maintained automatically by a trigger on `material` and `carbon_coefficient`.

### Access control

Supabase automatically publishes the `public` schema through its REST and GraphQL APIs. The third migration:

- turns on **row-level security** for every table;
- adds a **public read policy** to each table;
- adds **no write policies**, and revokes the write privileges Supabase gives its `anon` and `authenticated` roles by default.

As a result, anyone with the project's public key can read the registry through the API, but nobody can change it that way. Data is loaded only through migrations, the seed, or the secret `service_role` key, which must never be shared. The view `v_coefficient` uses `security_invoker`, so it follows the same rules.

---

## Set up the database

### Option A: locally with the Supabase CLI

You need [Docker Desktop](https://docs.docker.com/desktop/) (or another Docker engine) and the [Supabase CLI](https://supabase.com/docs/guides/local-development/cli/getting-started). On Windows, the CLI can be installed with Scoop:

```powershell
scoop bucket add supabase https://github.com/supabase/scoop-bucket.git
scoop install supabase
```

From the repository root:

```sh
supabase start      # starts local Supabase, applies the migrations and loads the seed
```

It prints the local URLs and keys. The database is at `postgresql://postgres:postgres@127.0.0.1:54322/postgres`, and Supabase Studio, a web interface for browsing tables, is at http://127.0.0.1:54323.

To rebuild the database from the repository at any time:

```sh
supabase db reset   # drops everything, reapplies all migrations, reloads seed.sql
```

To stop it: `supabase stop`.

### Option B: a hosted Supabase project

1. Create a project at [supabase.com/dashboard](https://supabase.com/dashboard). Note its **project ref** (the id in the project URL) and its database password.
2. Link this repository to it and apply the migrations:

   ```sh
   supabase login
   supabase link --project-ref <project-ref>
   supabase db push
   ```

3. Load the sample data, which `db push` does not load by default. Either run it with `psql` using the connection string from the dashboard (**Connect** → connection string):

   ```sh
   psql "<connection string>" -v ON_ERROR_STOP=1 -f supabase/seed.sql
   ```

   or paste the contents of `supabase/seed.sql` into the dashboard's **SQL Editor** and run it.

4. Optionally, run the tests against it:

   ```sh
   psql "<connection string>" -v ON_ERROR_STOP=1 -q -f tests/db_tests.sql
   ```

   The tests run inside a transaction that is rolled back, so they leave the data unchanged.

### Option C: plain PostgreSQL (no Supabase)

The migrations also run on any PostgreSQL 15 or later. The Supabase-specific privilege step is skipped automatically.

```sh
createdb carbon_aggregator
for f in supabase/migrations/*.sql supabase/seed.sql; do
  psql -d carbon_aggregator -v ON_ERROR_STOP=1 -q --single-transaction -f "$f"
done
```

---

## Querying the data

[examples/queries.sql](examples/queries.sql) has 12 commented examples. They cover:

- searching materials by keyword, and browsing the classification;
- all datasets for one material, with their provenance;
- how many datasets each material has;
- Australian-only datasets, and datasets that apply in one state;
- product-specific datasets, and finding a document by its EPD number;
- datasets valid on a given date;
- declared values next to normalised values;
- datasets covering a given module, and the source attributes kept verbatim.

For example, every dataset for 32 MPa concrete:

```sql
SELECT coefficient_id, gwp_value, gwp_unit, gwp_indicator, geography_code,
       source_type, source_identifier, dataset_version, product_name
FROM v_coefficient
WHERE material_id = 'concrete-ready-mix-32mpa';
```

The same data is available read-only through Supabase's REST API, with no extra code. Use the project URL and its public **anon / publishable** key:

```sh
# all materials
curl "$SUPABASE_URL/rest/v1/material?select=id,name,functional_unit" \
  -H "apikey: $SUPABASE_ANON_KEY"

# every dataset for one material
curl "$SUPABASE_URL/rest/v1/v_coefficient?material_id=eq.concrete-ready-mix-32mpa&select=coefficient_id,gwp_value,gwp_unit,source_type,source_identifier" \
  -H "apikey: $SUPABASE_ANON_KEY"
```

---

## Changing the database

- **Never edit a migration that has already been applied.** Add a new one instead: `supabase migration new <short_description>`, write the SQL, then run `supabase db reset` locally to check it.
- **Sample data:** edit `scripts/generate_sample_data.py`, then run `python scripts/generate_sample_data.py`. This rewrites `sample_data/sample_registry.json`, `sample_data/coefficients_flat.csv` and `seed.sql`. Do not edit those three files by hand.
- **Tests:** GitHub Actions runs on every push and pull request. It checks that the generated files are up to date, runs the migrations and `tests/db_tests.sql` on PostgreSQL 17, and runs `supabase db reset` with the real Supabase CLI followed by the same tests.

## Limitations

- **Everything is publicly readable.** That suits the open sample data. Before a source with `redistribution = 'restricted'` is loaded, the read policies need a rule that hides its values.
- **There is no write path apart from migrations, the seed and the service key.** Ingestion is a later stage.
- **The selection hierarchy is not implemented.** Consumers get every dataset for a material and must choose for themselves.
- **One unique key covers a source record, not its module set.** See the note under *Unique constraints*.
