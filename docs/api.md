# API (version 1)

The registry's public API is a read-only JSON API for carbon calculators, BIM tools and other applications. It has no server of its own: it is the `api_v1` schema of the database, served by Supabase's built-in REST layer (PostgREST). The schema is defined in [supabase/migrations/20261217000400_create_api_v1.sql](../supabase/migrations/20261217000400_create_api_v1.sql).

> **Development projects hold illustrative data.** Their values are fictional sample data. A production project holds only the curated real dataset, and publishes values only from sources classified `allowed` ([publication rules](#publication-rules-withheld-values-and-attribution)).

| Logical endpoint | REST URL (`GET`) | Returns |
|---|---|---|
| `/materials` | `/rest/v1/rpc/search_materials` | Materials, with search and filters |
| `/materials/{id}` | `/rest/v1/materials?id=eq.{id}` | One material |
| `/materials/{id}/datasets` | `/rest/v1/rpc/material_datasets?material_id={id}` | Every dataset of a material, with provenance |
| `/materials/{id}/products` | `/rest/v1/rpc/material_products?material_id={id}` | Product-specific options (EPDs, PCFs) for a project, ranked |
| `/materials/{id}/factor` | `/rest/v1/rpc/material_factor?material_id={id}` | The selected coefficient for a project, with the reason |
| `/datasets/{id}` | `/rest/v1/datasets?coefficient_id=eq.{id}` | One dataset, in any status |
| `/datasets/{id}/history` | `/rest/v1/rpc/dataset_history?coefficient_id={id}` | Its change history: created, imported, corrected, superseded, withdrawn, verified |
| `/material_classifications` | `/rest/v1/material_classifications` | Uniclass, NATSPEC and IFC codes of the materials |
| reference lists | `/rest/v1/categories`, `/geographies`, `/gwp_indicators`, `/lifecycle_modules`, `/source_types` | Controlled vocabularies |

The base URL is the Supabase project URL, e.g. `https://<project-ref>.supabase.co`, or `http://127.0.0.1:54321` for a local `supabase start`.

---

## Access

- **Read-only, public key only.** Send the project's public **anon / publishable** key in the `apikey` header. With legacy JWT-style keys (`eyJ…`), also send it as `Authorization: Bearer <key>`. Never put the `service_role` / secret key in an application: it bypasses every restriction.
- **Only `api_v1` is public.** The tables in `public` are not reachable through the API, and the API roles have no privileges on them. All writes are rejected. The other exposed schema, `admin_v1`, is the maintainer API: it refuses anyone who is not a signed-in maintainer ([administration.md](administration.md)).
- **CORS** is open: the Supabase API gateway answers preflight requests and sends `Access-Control-Allow-Origin: *`, so browser applications on any origin can call the API directly.

## Conventions

- **JSON**, `snake_case` field names. A field has the same name and meaning in every response.
- **Identifiers** are strings: material ids are readable slugs (`concrete-ready-mix-32mpa`); dataset ids (`coefficient_id`) are opaque.
- **Numbers** are exact decimals as published (JSON numbers). **Dates** are `YYYY-MM-DD`.
- **Parameters** go in the query string with the names shown. Unspecified optional parameters take their defaults.
- **Withheld values and attribution.** Every dataset has `value_withheld`, `withheld_reason` and `attribution`. See [Publication rules](#publication-rules-withheld-values-and-attribution).

### Publication rules: withheld values and attribution

The registry lists every dataset it knows of, and publishes a value if its source is classified `allowed`. Each source is reviewed in the [source register](licensing/source-register.md) and classified `allowed`, `restricted` or `unknown` (the dataset field `redistribution`). Every dataset returns its source's `licence` summary, `attribution` and `source_url`: **an application that uses the values is responsible for following the publisher's terms in its own use.**

For a dataset from a `restricted` or `unknown` source:

- `value_withheld` is `true` and `withheld_reason` says why;
- `gwp_value`, `declared_value`, `normalisation_note` and `source_attributes` are `null`;
- everything else is shown: material, product, scope, source document, version, validity and `source_url`, so a user can obtain the value from the publisher;
- the selection engine never selects it, and a designer's choice of it returns `incompatible_choice` with the failed check `value_withheld`.

`attribution` holds the source credit to show with the value (or `null`). **If you display or reuse a value whose `attribution` is set, show that text with it.**

```json
{
  "coefficient_id": "coef-0010",
  "product_name": "Pre-painted Zn-Al coated sheet, 0.42 mm BMT",
  "gwp_value": null,
  "declared_value": null,
  "declared_unit": "t",
  "source_identifier": "PCF-EXAMPLE-0001",
  "source_url": "https://example.org/registry-sample/PCF-EXAMPLE-0001",
  "redistribution": "restricted",
  "value_withheld": true,
  "withheld_reason": "The registry does not serve values from this source. See source_url to obtain it from the publisher.",
  "attribution": null
}
```

(From the sample data, where one fictional source is marked restricted and one unknown to show these cases.)

### Pagination

List endpoints (everything except `factor`) are paginated:

| | |
|---|---|
| Default page size | 1,000 rows (all rows, up to the maximum) |
| Maximum page size | 1,000 rows per response (`max_rows`); larger results are cut at 1,000 |
| Paging | `limit` and `offset` query parameters, or a `Range: 0-49` header |
| Total count | Send `Prefer: count=exact`; the total is after the `/` in the `Content-Range` response header, e.g. `0-49/312` |

Results have a stable order (documented per endpoint). Standard PostgREST query features also work on list endpoints: `select=` to choose fields, `order=`, and column filters such as `geography_code=eq.AU-VIC`.

### Errors

Errors use HTTP status codes and a JSON body:

```json
{
  "code": "invalid_parameter",
  "message": "Cannot convert a value per m3 into a value per t",
  "details": "parameter: unit",
  "hint": "Converting between mass, volume and area needs a density or thickness, which the registry does not hold. Use the material's functional unit (m3)."
}
```

| Status | `code` | When |
|---|---|---|
| 400 | `invalid_parameter` | A parameter value is not valid. `details` names the parameter (`parameter: <name>`) and `hint` usually lists the valid values. |
| 404 | `not_found` | The material, product or dataset in the request does not exist. `details` names the parameter. |
| 400 / 404 | `PGRST…` or a PostgreSQL code | Raised by the REST layer itself, e.g. a value of the wrong type such as `assessment_date=31/12/2026` (400, `22007`), or an unknown parameter name on a function (404, `PGRST202`). |
| 401 | | Missing or wrong `apikey` |

"No compatible dataset" is **not** an error: `factor` answers 200 with `status: "no_compatible_dataset"`.

---

## `GET /materials`

`/rest/v1/rpc/search_materials`

| Parameter | Default | Meaning |
|---|---|---|
| `q` | none | Text search on name and description (words, any order), or part of a name |
| `category` | none | Category id; includes its subcategories (`metals` includes `metals.steel`) |
| `functional_unit` | none | `kg`, `m3` or `m2` |

Ordered by name. Fields:

| Field | |
|---|---|
| `id`, `name`, `description` | The material |
| `category_id`, `category_name`, `category_path` | Its category, and the path from the top (`Timber > Engineered timber`) |
| `functional_unit` | The unit its values are given per |
| `dataset_count` | Active datasets |
| `product_dataset_count` | Active product-specific datasets (EPDs and PCFs) |
| `classifications` | Codes in external schemes: an array of `{scheme, scheme_version, code, title}`, with `scheme` one of `Uniclass`, `NATSPEC`, `IFC`; `[]` when none is mapped |

```json
[{
  "id": "timber-glulam",
  "name": "Glued laminated timber (glulam)",
  "description": "Glued laminated timber to AS/NZS 1328.",
  "category_id": "timber.engineered",
  "category_name": "Engineered timber",
  "category_path": "Timber > Engineered timber",
  "functional_unit": "m3",
  "dataset_count": 1,
  "product_dataset_count": 1,
  "classifications": []
}]
```

Errors: unknown `category` or `functional_unit` → 400.

## `GET /materials/{id}/datasets`

`/rest/v1/rpc/material_datasets?material_id={id}`

Every dataset of the material, active or not, compatible or not. This endpoint lists; it does not choose.

| Parameter | Default | Meaning |
|---|---|---|
| `material_id` | required | |
| `geography` | none | Only datasets with exactly this geography code (`AU-VIC`, `AU`, `GLO`…) |
| `australian_only` | `false` | Only Australian datasets (national, state or territory) |
| `indicator` | none | Only this GWP indicator |
| `source_type` | none | `EPD`, `PCF`, `NABERS`, `AUSLCI` or `CUSTOM` |
| `product_specific_only` | `false` | Only datasets for a specific product |
| `valid_on` | none | Only datasets whose document is valid on this date (no expiry counts as valid) |

Ordered active first, then by source priority, Australian first, geography, highest value, id.

Fields (the **dataset** fields, shared by every endpoint that returns a dataset):

| Group | Fields |
|---|---|
| Identity | `coefficient_id`, `status` (`active`, `superseded`, `withdrawn`), `material_id`, `material_name` |
| Product | `product_id`, `product_name`, `product_code`, `manufacturer_id`, `manufacturer_name`, `is_product_specific`, `data_specificity` (`product`, `manufacturer`, `industry-average`, `generic`) |
| Value | `gwp_value`, `gwp_unit` (e.g. `kgCO2e/m3`), `unit` (the material's functional unit), `value_withheld`, `withheld_reason` (null when published) |
| As published | `declared_value`, `declared_value_unit`, `declared_quantity`, `declared_unit`, `normalisation_note` |
| Scope | `gwp_indicator`, `characterisation_method`, `system_boundary`, `modules` (array) |
| Geography | `geography_code`, `geography_name`, `is_australian` |
| Source | `source_type`, `source_priority`, `data_source_id`, `data_source_name`, `publisher`, `licence`, `redistribution` (`allowed`, `restricted`, `unknown`), `attribution` |
| Document | `source_document_id`, `source_identifier` (e.g. the EPD number), `document_title`, `dataset_version`, `standard`, `pcr`, `third_party_verified`, `publication_date`, `valid_from`, `valid_until`, `source_url` |
| Record | `source_record_id`, `source_record_name`, `retrieved_at`, `source_attributes`, `document_attributes` (source-specific fields, verbatim) |
| Status history | `superseded_by` (the dataset that replaces it, after a correction or a new document version), `status_reason`, `status_changed_at` |
| Registry check | `registry_checked_by`, `registry_checked_on`, `registry_check_result` (`match`: checked value by value against the source; `approved`: an automated import approved as a run; null: not yet checked). Separate from `third_party_verified`, which is the source's own verification |

Errors: unknown material → 404; unknown `geography`, `indicator` or `source_type` → 400.

## `GET /materials/{id}/products`

`/rest/v1/rpc/material_products?material_id={id}`

The product-specific datasets (EPDs and PCFs) a designer can choose from, checked against a project context with the [selection rules](selection-rules.md). Incompatible products are listed too, with the reasons.

| Parameter | Default | Meaning |
|---|---|---|
| `material_id` | required | |
| `location` | `AU` | `AU` or a state or territory, e.g. `AU-VIC` |
| `assessment_date` | today | |
| `indicator` | `GWP-total` | |
| `modules` | `A1-A3` | e.g. `A1-A3`, `C1-C4`, `A1-A3,D` |
| `allow_non_australian` | `true` | |

Ordered by rank (compatible first), then manufacturer and product name. Fields: a subset of the dataset fields (`coefficient_id`, `product_id`, `product_name`, `product_code`, `manufacturer_id`, `manufacturer_name`, `gwp_value`, `gwp_unit`, `gwp_indicator`, `modules`, `geography_code`, `is_australian`, `source_type`, `source_identifier`, `dataset_version`, `publication_date`, `valid_until`, `source_url`, `value_withheld`, `attribution`), plus:

| Field | |
|---|---|
| `is_compatible` | Passes every compatibility check for this context |
| `exclusion_reasons` | The checks it fails: `status`, `indicator`, `modules`, `not_yet_valid`, `expired`, `geography`, `value_withheld` |
| `rank` | Its position in the selection ranking among all compatible datasets of the material (not only products); null if not compatible |
| `is_default_selection` | It is what `factor` returns when no product is chosen |

```json
{
  "coefficient_id": "coef-0001",
  "product_id": "prd-readymix-n32-std",
  "product_name": "N32 standard mix",
  "manufacturer_name": "Example Readymix Pty Ltd",
  "gwp_value": 339,
  "gwp_unit": "kgCO2e/m3",
  "geography_code": "AU-VIC",
  "source_type": "EPD",
  "source_identifier": "EPD-EXAMPLE-0001",
  "valid_until": "2029-03-14",
  "is_compatible": true,
  "exclusion_reasons": [],
  "rank": 1,
  "is_default_selection": true,
  "value_withheld": false
}
```

Errors: as for `factor`.

## `GET /materials/{id}/factor`

`/rest/v1/rpc/material_factor?material_id={id}`

The one coefficient to use for a project, chosen by the [selection rules](selection-rules.md), or the designer's own choice.

| Parameter | Default | Meaning |
|---|---|---|
| `material_id` | required | |
| `location` | `AU` | `AU` or a state or territory |
| `assessment_date` | today | The date the value must be valid on |
| `indicator` | `GWP-total` | |
| `modules` | `A1-A3` | |
| `allow_non_australian` | `true` | Allow international fallback data |
| `unit` | the material's unit | The same unit, or `t` for a kg material. Other conversions are rejected. |
| `product_id` | none | Designer's choice of product |
| `coefficient_id` | none | Designer's choice of dataset (not with `product_id`) |

Returns one JSON object (abridged):

```json
{
  "status": "selected",
  "selection_mode": "default",
  "rule_version": "1.1",
  "request": {
    "material_id": "concrete-ready-mix-32mpa", "location": "AU-VIC", "assessment_date": "2026-12-31",
    "indicator": "GWP-total", "modules": ["A1", "A2", "A3"], "allow_non_australian": true,
    "product_id": null, "coefficient_id": null, "unit": "m3"
  },
  "selected": {
    "coefficient_id": "coef-0001",
    "gwp_value": 339,
    "gwp_unit": "kgCO2e/m3",
    "product_name": "N32 standard mix",
    "manufacturer_name": "Example Readymix Pty Ltd",
    "source_type": "EPD",
    "source_identifier": "EPD-EXAMPLE-0001",
    "dataset_version": "1.1",
    "valid_until": "2029-03-14",
    "source_url": "https://example.org/registry-sample/EPD-EXAMPLE-0001",
    "value_withheld": false,
    "withheld_reason": null,
    "attribution": null,
    "...": "every other dataset field"
  },
  "unit": "m3",
  "unit_conversion_factor": 1,
  "reason": {
    "summary": "Selected the EPD dataset for AU-VIC (state or territory): it has the highest value among equally ranked datasets (the conservative default).",
    "decided_by": "highest_value",
    "geography_level": "state_or_territory",
    "geography_code": "AU-VIC",
    "source_type": "EPD",
    "source_priority": 1,
    "rank": 1,
    "default_coefficient_id": "coef-0001",
    "checks": ["status", "indicator", "modules", "not_yet_valid", "expired", "geography", "value_withheld"],
    "ranking": ["geography", "source_priority", "highest_value", "newest_publication", "coefficient_id"]
  },
  "compatible_alternatives": 3,
  "product_specific_alternatives": 2,
  "excluded_count": 0,
  "excluded_by_reason": { "status": 0, "indicator": 0, "modules": 0, "not_yet_valid": 0, "expired": 0, "geography": 0, "value_withheld": 0 },
  "failed_checks": []
}
```

- `status` is `selected`, `no_compatible_dataset` or `incompatible_choice`. In the last two, `selected` is `null`.
- `selected` has every dataset field. `gwp_value` and `gwp_unit` are in the requested `unit`; `declared_*` fields are as published.
- `failed_checks` lists, for an incompatible choice, each chosen dataset and the checks it failed. Nothing else is substituted.

The full meaning of each field is in [selection-rules.md §6](selection-rules.md#6-the-result).

Errors: unknown material, product or dataset → 404; invalid `location`, `assessment_date`, `indicator`, `modules` or `unit`, a product or dataset of another material, or both `product_id` and `coefficient_id` → 400.

## `GET /datasets/{id}/history`

`/rest/v1/rpc/dataset_history?coefficient_id={id}`

The change history of a dataset. It includes:

- the dataset's own events;
- the events of its source document;
- the correction that replaced it, if any (its `corrected` event links back through `related_id`).

Oldest first.

| Field | |
|---|---|
| `occurred_at` | When |
| `entity_type`, `entity_id` | `coefficient` or `document`, and its id |
| `action` | `created`, `imported`, `corrected`, `corrected (re-import)`, `superseded`, `withdrawn`, `verified`, `updated` (document metadata) |
| `actor` | Who: a maintainer's name, or the import (never an email) |
| `reason` | Why, as recorded |
| `related_id` | For `superseded`, the replacing dataset; for `corrected`, the dataset it corrects |
| `run_id` | The import run, if the change came from one |

```json
[{"occurred_at": "2026-12-17T03:12:09Z", "entity_type": "coefficient", "entity_id": "coef-0002", "action": "imported",
  "actor": "real dataset (real_data/registry.json)", "reason": "Curated real dataset, checked twice against the sources (…)", "related_id": null, "run_id": null},
 {"occurred_at": "2027-02-01T22:40:51Z", "entity_type": "coefficient", "entity_id": "coef-0002", "action": "superseded",
  "actor": "A. Maintainer", "reason": "Declared value mistyped (p. 12)", "related_id": "0195…", "run_id": null},
 {"occurred_at": "2027-02-01T22:40:51Z", "entity_type": "coefficient", "entity_id": "0195…", "action": "corrected",
  "actor": "A. Maintainer", "reason": "Declared value mistyped (p. 12)", "related_id": "coef-0002", "run_id": null}]
```

Errors: unknown dataset → 404.

## Reference lists

Plain views; sort them with `order=`: `categories` (`id`, `parent_id`, `name`, `description`, `path`, `depth`), `geographies` (`code`, `name`, `parent_code`, `is_australian`), `gwp_indicators` (`code`, `name`, `includes_biogenic`, `description`), `lifecycle_modules` (`code`, `stage`, `name`, `sort_order`), `source_types` (`code`, `name`, `priority_rank`, `description`), `material_classifications` (`material_id`, `material_name`, `scheme`, `scheme_version`, `code`, `title`, `notes`). Also `materials` and `datasets`, with the fields above, for lookups by id and custom filters.

---

## Examples with curl

```sh
export SUPABASE_URL=https://<project-ref>.supabase.co     # or http://127.0.0.1:54321
export SUPABASE_ANON_KEY=<anon or publishable key>
H="apikey: $SUPABASE_ANON_KEY"
```

```sh
# Search materials
curl "$SUPABASE_URL/rest/v1/rpc/search_materials?q=concrete" -H "$H"

# Metals, including subcategories, 5 at a time, with the total count
curl "$SUPABASE_URL/rest/v1/rpc/search_materials?category=metals&limit=5&offset=0" -H "$H" -H "Prefer: count=exact" -i

# One material
curl "$SUPABASE_URL/rest/v1/materials?id=eq.concrete-ready-mix-32mpa" -H "$H"

# All Australian EPD datasets of a material, a few fields
curl "$SUPABASE_URL/rest/v1/rpc/material_datasets?material_id=concrete-ready-mix-32mpa&australian_only=true&source_type=EPD&select=coefficient_id,product_name,gwp_value,gwp_unit,geography_code" -H "$H"

# The coefficient for a Victorian project, today
curl "$SUPABASE_URL/rest/v1/rpc/material_factor?material_id=concrete-ready-mix-32mpa&location=AU-VIC" -H "$H"

# Cement in kgCO2e per tonne
curl "$SUPABASE_URL/rest/v1/rpc/material_factor?material_id=cement-general-purpose&unit=t" -H "$H"
```

The designer's-choice flow:

```sh
# 1. Which products can be used on this project?
curl "$SUPABASE_URL/rest/v1/rpc/material_products?material_id=concrete-ready-mix-32mpa&location=AU-VIC&is_compatible=is.true&select=product_id,product_name,gwp_value,rank,is_default_selection" -H "$H"

# 2. Use the chosen one
curl "$SUPABASE_URL/rest/v1/rpc/material_factor?material_id=concrete-ready-mix-32mpa&location=AU-VIC&product_id=prd-readymix-n32-lc" -H "$H"
# -> "status": "selected", "selection_mode": "designer_choice"

# 3. The same product on a NSW project is not compatible: nothing is substituted
curl "$SUPABASE_URL/rest/v1/rpc/material_factor?material_id=concrete-ready-mix-32mpa&location=AU-NSW&product_id=prd-readymix-n32-lc" -H "$H"
# -> "status": "incompatible_choice", "selected": null, "failed_checks": [{"coefficient_id": "coef-0002", "failed_checks": ["geography"]}]
```

## Using the API from JavaScript

### With `fetch`

```js
const SUPABASE_URL = "https://<project-ref>.supabase.co";
const SUPABASE_ANON_KEY = "<anon or publishable key>";   // public, read-only: safe in a browser

async function registry(fn, params = {}) {
  const url = new URL(`/rest/v1/rpc/${fn}`, SUPABASE_URL);
  for (const [k, v] of Object.entries(params)) if (v != null) url.searchParams.set(k, v);
  const res = await fetch(url, { headers: { apikey: SUPABASE_ANON_KEY } });
  const body = await res.json();
  if (!res.ok) throw new Error(`${body.message} (${body.details ?? body.code})`);
  return body;
}

const factor = await registry("material_factor", {
  material_id: "concrete-ready-mix-32mpa", location: "AU-VIC", assessment_date: "2026-12-31",
});
if (factor.status === "selected") {             // a selected value is never withheld
  const kg = 120 * factor.selected.gwp_value;   // 120 m3 of concrete
  console.log(`${kg} kgCO2e`, factor.reason.summary);
  if (factor.selected.attribution) console.log(factor.selected.attribution);   // show it with the value
}
```

### With `supabase-js`

```js
import { createClient } from "@supabase/supabase-js";

const registry = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, { db: { schema: "api_v1" } });

// GET /materials/{id}/factor
const { data: factor, error } = await registry.rpc("material_factor", {
  material_id: "concrete-ready-mix-32mpa", location: "AU-VIC",
}, { get: true });
if (error) throw new Error(`${error.message} (${error.details})`);

// GET /materials, a page of 20, with the total
const { data: materials, count } = await registry
  .rpc("search_materials", { q: "steel" }, { get: true, count: "exact" })
  .range(0, 19);

// GET /materials/{id}/products, compatible only
const { data: products } = await registry
  .rpc("material_products", { material_id: "concrete-ready-mix-32mpa", location: "AU-VIC" }, { get: true })
  .eq("is_compatible", true);

// Lookup by id
const { data: dataset } = await registry.from("datasets").select("*").eq("coefficient_id", "coef-0001").single();
```

`{ get: true }` sends a `GET` request, which browsers and proxies can cache; without it, supabase-js uses `POST` with the parameters as a JSON body, which also works.

---

## Setting up the API

**Local:** `supabase start` serves it at `http://127.0.0.1:54321/rest/v1/`. [supabase/config.toml](../supabase/config.toml) exposes `api_v1` and the maintainer API `admin_v1` (refused to anyone who is not a signed-in maintainer), with `max_rows = 1000`.

**Hosted Supabase project:** after `supabase db push`, set the same in the dashboard, which does not read `config.toml`. Under **Project Settings → Data API**:

- **Exposed schemas:** `api_v1` and `admin_v1`. Remove `public` (and `graphql_public` if listed).
- **Max rows:** 1000.

The migration already removes the API roles' access to the `public` tables, so they stay private even if `public` were exposed by mistake.

**Supabase advisor warnings.** The database linter reports the `api_v1` views as "security definer views" and the functions as "security definer functions". This is intended: they run with their owner's rights so that the API role can read the registry through `api_v1` without any access to the tables. They are read-only and expose only published fields.

## Versioning

`api_v1` is a stable contract. Within version 1, changes are additive only: new endpoints, new optional parameters (with defaults that keep current behaviour), new response fields. Renaming or removing a field or parameter, or changing its meaning, needs a new schema, `api_v2`, served alongside `api_v1` for a transition period. Changes to the selection rules are tracked separately by `rule_version` ([selection-rules.md §7](selection-rules.md#7-rule-versions)).
