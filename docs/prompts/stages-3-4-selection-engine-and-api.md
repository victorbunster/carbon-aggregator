# Prompt: Stages 3 and 4 (selection engine and API)

Implementation brief for roadmap stages 3 and 4. Agreed on 2026-12-17; not yet implemented. It replaces the earlier separate API and selection-engine prompts.

```text
Stages 3 and 4: Selection engine and API

Using the existing Australian Construction Embodied Carbon Registry database (Stage 2),
implement (A) the coefficient selection engine and then (B) the registry's first
programmatic interface, which uses it. Complete and test Part A before starting Part B.

General constraints
- Supabase / PostgreSQL only. Do not build a separate backend.
- All changes are new SQL migrations. Do not edit applied migrations.
- Add views and functions only: no new tables and no changes to the existing tables.
- The registry keeps every dataset. Selection is a read-only calculation on top of the
  data and never deletes, hides or modifies records.

=========================================================================================
PART A: Selection engine (Stage 3)
=========================================================================================

Objective
Given a material and a project context, return the most appropriate carbon coefficient,
and explain why it was chosen and why the others were not. By default the engine chooses;
a designer can instead choose a specific product (EPD or PCF) or dataset.

Inputs
- material_id (required)
- project location: an Australian state or territory code (e.g. AU-VIC), or AU
- assessment date (default: today)
- GWP indicator (default: GWP-total)
- life-cycle modules (default: A1-A3)
- allow_non_australian (default: true): whether global fallback data may be selected
- unit (optional; default: the material's functional unit): the unit the value is
  returned per. Only conversions within the same dimension are possible, by scaling
  (e.g. kg to t). Converting between mass, volume and area needs densities or
  thicknesses, which the database does not hold: such a request is rejected with a clear
  error, never answered with an estimated value.
- product_id (optional): the designer's chosen product
- coefficient_id (optional): the designer's chosen dataset
  Give at most one of product_id and coefficient_id. Either must belong to the material.

Step 1: Compatibility checks (a dataset failing any check is not eligible)
- Status is active.
- GWP indicator matches exactly. Do not treat GWP (EN 15804+A1), GWP-total (A2) and
  GWP-GHG as interchangeable, and do not convert between them.
- The dataset covers exactly the requested set of life-cycle modules.
- The source document is valid on the assessment date. Expired documents are excluded,
  but reported. Documents without an expiry date (e.g. NABERS or AusLCI releases) count
  as valid.
- Geography applies to the project location: the same state or territory, Australia
  (AU), or, only if allow_non_australian is true, global data (GLO, RoW). Use the
  geography hierarchy in the database, not hard-coded lists.
- The unit always equals the material's functional unit; the database already enforces
  this.

Step 2: Selection
- Default (no product or dataset chosen): rank the eligible datasets:
  1. Geographic specificity: state or territory > Australia > global.
  2. Source priority: EPD > PCF > NABERS > AusLCI > custom, read from
     source_type.priority_rank. The hierarchy must stay configurable: reordering it is a
     data change (a migration updating priority_rank), and adding a source type is a new
     row. No code change is needed for either.
  3. Highest gwp_value (the conservative choice when the product is not yet known,
     e.g. several manufacturers' EPDs for the same material).
  4. Most recent publication date.
  5. Coefficient id, so the result is always deterministic.
- Designer's choice (product_id or coefficient_id given): use the chosen product's
  dataset, or the chosen dataset, if it passes the compatibility checks, even when another
  dataset would rank higher. If it fails, return status incompatible_choice with the
  checks it failed. Do not silently substitute another dataset.

Output
- status: selected, no_compatible_dataset or incompatible_choice
- selection_mode: default or designer_choice
- the selected coefficient
- rule_version (e.g. "1.0"), recorded in the code and documentation; change it whenever
  the rules change
- the reason: which geography level and source type won, and the criteria applied
- the number of compatible alternatives, and how many of them are product-specific
  (EPD or PCF) options the designer could choose instead
- the number of excluded datasets, by reason (indicator, modules, expired, geography,
  status)

Implementation
- SQL functions (STABLE, read-only) in their own schema, so the API and any other client
  use exactly the same logic.
- A second function that returns every dataset for the request with its product,
  manufacturer, eligibility, exclusion reason and rank, and marks the default selection.
  It serves transparency, debugging and the list of product options in Part B.

Part A deliverables
1. Migration(s) with the selection functions.
2. docs/selection-rules.md: the rules, their order, the rationale, designer choice, and
   the rule version. Replace the example query in docs/data-model.md section 7 with a
   reference to it.
3. Tests covering every compatibility check, ranking step and selection mode, including:
   state data preferred over national data; custom fallback selected only when nothing
   Australian is compatible; an expired EPD excluded; an indicator mismatch excluded;
   the highest of several product EPDs selected by default; a designer's choice of a
   lower-carbon EPD honoured; a designer's choice of an incompatible or expired EPD
   returned as incompatible_choice; a product from another material rejected; ties
   resolved deterministically; no compatible dataset. Extend the sample data generator
   (e.g. EPDs from two manufacturers for the same material) if needed to cover these.
4. Worked examples in docs/selection-rules.md where the selected source changes because of
   data availability or incompatibility, e.g.: EPD selected; the EPD has expired so
   NABERS is selected; only AusLCI covers the requested modules; a state dataset beats a
   national EPD; nothing Australian is compatible so the custom fallback is selected.
5. Update the browser demo to call the selection function instead of its own copy of the
   rule.

=========================================================================================
PART B: API (Stage 4)
=========================================================================================

Objective
Allow external applications, such as carbon calculators and BIM tools, to search
construction materials, see the product-specific options for each, and retrieve their
embodied carbon coefficients.

Technology
- Use Supabase's built-in REST API.
- Expose the API through a dedicated, versioned schema (api_v1) of views and SQL
  functions. Stop exposing the underlying tables directly, so the database can change
  without breaking clients.
- Use a Supabase Edge Function only if an endpoint cannot be expressed as a view or
  function, and explain why.

Endpoints
The Supabase REST URLs will differ from the logical paths below; document both.
1. Search materials (GET /materials)
   Optional filters: text search on name and description; category, including its
   subcategories; functional unit. Return id, name, category path, functional unit, the
   number of datasets and the number of product-specific datasets.
2. Material datasets (GET /materials/{id}/datasets)
   Return every dataset for the material. Optional filters: geography, Australian-only,
   GWP indicator, source type, product-specific only, valid on a given date.
3. Product options (GET /materials/{id}/products)
   List the product-specific datasets (EPDs and PCFs) for the material, with manufacturer,
   product name and code, source type, document identifier, validity and gwp_value.
   Accept the same project context as /factor, and for each option show whether it is
   compatible (with the reason if not), its rank, and which one the default selection
   would choose. Designers use this list to choose a product and pass its id to /factor.
4. Selected factor (GET /materials/{id}/factor)
   Call the Part A selection engine with the same inputs, including the optional unit,
   product_id and coefficient_id. Return its full output: status, selection mode, the
   selected dataset, rule version, reason, and the alternative and exclusion counts. If no
   dataset is compatible, return no_compatible_dataset, not an arbitrary record.

Response fields (snake_case, identical across endpoints)
- Normalised value (gwp_value) and unit (kgCO2e/kg, kgCO2e/m3 or kgCO2e/m2), plus the
  value as originally declared
- GWP indicator and characterisation method
- System boundary and life-cycle modules
- Geography code, name and whether it is Australian
- Provenance: source type, data source, document identifier, version, publication date,
  validity period, URL and source record id
- Licence and redistribution status
- value_withheld (boolean) with a withheld_reason. Stage 5 will withhold values from
  sources whose terms do not allow redistribution (gwp_value and declared values null,
  provenance still shown). Include the fields now, always false for the sample data, so
  that Stage 5 does not change the response format.
- Data specificity, and product and manufacturer where applicable

Requirements
- Australian construction scope. Non-Australian fallback data may be returned but must be
  clearly identified by its geography.
- JSON responses, with pagination for lists (state the default and maximum page size).
- Read-only access with the public (anon / publishable) key, using the existing row-level
  security. Clients must never need the service-role key, and it must not appear in
  documentation or examples.
- Browser applications on other domains must be able to call the API (CORS).
- An unknown material, product or dataset id returns a clear not-found response.
- Invalid parameters (unknown geography, indicator or module, or an unsupported unit
  conversion) return a clear error that names the parameter.

Part B deliverables
1. Migrations creating the api_v1 schema, and the Supabase configuration to expose it.
2. Automated tests for each endpoint and for permissions.
3. Example requests (curl) and responses, using the sample data, including the
   designer-choice flow: list product options, then request the factor for a chosen
   product.
4. API documentation: endpoints, parameters, response fields, errors, pagination and the
   versioning policy.
5. Instructions for connecting an external JavaScript application, using both fetch and
   supabase-js.

=========================================================================================
Across both parts
=========================================================================================
- All tests run in CI against PostgreSQL 17 and the Supabase CLI.
- Update the READMEs and the repository layout.
- Do not build a user interface, authentication system, write endpoints or automated
  ingestion yet. Do not load real (non-sample) data.
```
