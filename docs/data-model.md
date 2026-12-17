# Data model: Australian Construction Embodied Carbon Registry

Status: Stage 1 design (the minimum viable data model). Stage 2 implements it as a Supabase database: see [supabase/README.md](../supabase/README.md). Stage 2 also adds uniqueness and validation rules, which are described there.

| File | Contents |
|---|---|
| [supabase/migrations/](../supabase/migrations/) | The schema (tables, keys, constraints, indexes, view), reference data, and access control, as Supabase migrations (PostgreSQL 15+) |
| [supabase/seed.sql](../supabase/seed.sql) | Imports the sample dataset (the JSON file below) into the database |
| [sample_data/sample_registry.json](../sample_data/sample_registry.json) | The 24 illustrative coefficient records and their materials, products and sources, as JSON, one array per entity |
| [sample_data/coefficients_flat.csv](../sample_data/coefficients_flat.csv) | The 24 records flattened, one row each |
| [scripts/generate_sample_data.py](../scripts/generate_sample_data.py) | Generates the JSON, the CSV and the seed. Edit this, not the generated files |
| [tests/](../tests/) | Integrity checks on the sample data, and database tests |

> **The sample data is illustrative.** Manufacturers, products, EPD numbers, record ids and document URLs are fictional. The GWP values only indicate typical Australian magnitudes. Do not use them for design or reporting.

---

## 1. Design in one paragraph

The model has three separate parts. A **material** is a stable, generic identity, such as "Ready-mix concrete, 32 MPa", that calculators and BIM objects map to. A **carbon coefficient** is one GWP figure taken from one source. A **source document** is the versioned publication the figure came from, such as an EPD, a PCF report or a database release. One material can have any number of coefficients, from different sources, geographies, products and indicators. The registry stores all of them and does not merge them. It normalises each value to the material's functional unit and keeps the value exactly as the source declared it. Choosing the "best" coefficient is a query over these records. It is not built into the stored data.

## 2. Entity-relationship diagram

```mermaid
erDiagram
    material_category ||--o{ material_category : "parent of"
    material_category ||--o{ material : classifies
    material ||--o{ product : "is generic type of"
    manufacturer ||--o{ product : makes
    material ||--o{ carbon_coefficient : "described by"
    product |o--o{ carbon_coefficient : "optionally specific to"
    source_type ||--o{ data_source : "typed as"
    data_source ||--o{ source_document : publishes
    source_document ||--o{ carbon_coefficient : "provides"
    geography ||--o{ carbon_coefficient : "scopes"
    gwp_indicator ||--o{ carbon_coefficient : "measured as"
    carbon_coefficient ||--|{ carbon_coefficient_module : covers
    lifecycle_module ||--o{ carbon_coefficient_module : ""
```

The tables fall into three groups:

| Group | Tables | Purpose |
|---|---|---|
| Material identity | `material_category`, `material`, `manufacturer`, `product` | What the figure is about |
| Provenance | `data_source`, `source_document` | Where it came from, which version, how long it is valid, under what licence |
| Records | `carbon_coefficient`, `carbon_coefficient_module` | The figure itself and the life-cycle modules it covers |
| Reference | `source_type`, `geography`, `lifecycle_module`, `gwp_indicator` | Controlled vocabularies, including the source priority order |

## 3. Entities

### 3.1 Material identity

**`material_category`**: a two-level tree owned by the registry (for example `metals` → `metals.steel`). `parent_id` points to the parent category. The registry uses its own tree so that it does not depend on Uniclass, NATSPEC or similar schemes. A mapping table for those schemes can be added later (see §9).

**`material`**: the generic material, independent of any dataset. `id` is a stable, human-readable slug (`steel-reinforcing-bar`) and serves as the public API identifier. `functional_unit` (`kg`, `m3` or `m2`) is the unit that every coefficient for this material is normalised to. A composite foreign key, `carbon_coefficient(material_id, unit) → material(id, functional_unit)`, enforces this. As a result, all coefficients for one material can always be compared on unit.

**`manufacturer`**: a company. `abn` is optional and gives a reliable Australian match key when records are ingested.

**`product`**: a specific commercial product, concrete mix or product family covered by an EPD. It belongs to exactly one material and one manufacturer. A second composite foreign key, `(product_id, material_id) → product(id, material_id)`, ensures a product-specific coefficient is always filed under that product's own material.

### 3.2 Provenance

**`source_type`**: one of the five permitted kinds of source. `priority_rank` holds the brief's preference order:

| Rank | Code | Meaning |
|---|---|---|
| 1 | `EPD` | Verified Environmental Product Declaration (EN 15804 / ISO 21930) |
| 2 | `PCF` | Product carbon footprint (ISO 14067) |
| 3 | `NABERS` | NABERS embodied emissions material data |
| 4 | `AUSLCI` | AusLCI national LCI database |
| 5 | `CUSTOM` | Custom fallback data curated by the registry, for example from published literature. Fallback only |

**`data_source`**: a publisher or channel, such as EPD Australasia (a programme operator), AusLCI, NABERS, a manufacturer that publishes PCFs, or the registry's own custom fallback data. It records the licence, whether redistribution is `allowed`, `restricted` or `unknown`, and any `attribution` text the licence requires (added in stage 5). The public API publishes values only from `allowed` sources; the others are listed with their provenance but their values withheld. Each source's classification comes from the [source register](licensing/source-register.md); see also §9.

**`source_document`**: one versioned publication, such as an EPD, a PCF report, or a single release of NABERS, AusLCI or the custom fallback set. It holds the source identifier (`external_id`, for example an EPD registration number), the dataset version (`version`), `publication_date`, the validity period (`valid_from`, `valid_until`), the original `url`, the standard and PCR, and whether it was third-party verified. The natural key is `(data_source_id, external_id, version)`. A new EPD version is therefore a new row, and the old version is kept. For database releases, `valid_until` is NULL.

### 3.3 Records

**`carbon_coefficient`**: one GWP value. Each record states:

| Requirement | Field(s) |
|---|---|
| Material identifier and name | `material_id` → `material.name` |
| Product and manufacturer | `product_id` (nullable) → `product.manufacturer_id` |
| GWP value | `gwp_value` (normalised, kgCO2e per 1 `unit`) |
| Unit | `unit` (always the material's functional unit) |
| Declared / reference quantity | `declared_value`, `declared_value_unit`, `declared_quantity`, `declared_unit` (as published) |
| GWP indicator | `gwp_indicator` (`GWP-total`, `GWP-fossil`, `GWP-GHG`, A1-era `GWP`, …) |
| Methodology | `characterisation_method` on the coefficient, plus `standard` and `pcr` on the document |
| Life-cycle modules / boundary | `carbon_coefficient_module` rows, plus `system_boundary` |
| Geography | `geography_code` |
| Source type and identifier | via `source_document` → `data_source.source_type`; `source_document.external_id`; `source_record_id` for the location within the document |
| Publication date and validity | `source_document.publication_date`, `valid_from`, `valid_until` |
| Original source URL | `source_url` if a deep link exists, otherwise `source_document.url` |
| Dataset version | `source_document.version` |

Other fields:

- **`data_specificity`** (`product`, `manufacturer-average`, `industry-average`, `generic`) records how representative the value is. It is needed to separate a single low-carbon mix from an industry average.
- **Declared and normalised values are both stored.** The source's own figure (for example 1.24 tCO2e per 1 t, or 0.77 kgCO2e per brick) is kept unchanged. `gwp_value` is the normalised figure, and `normalisation_factor` and `normalisation_note` record how it was derived. A CHECK constraint ensures that `gwp_value = declared_value × (1000 if tCO2e) ÷ declared_quantity × normalisation_factor`, so the normalised number cannot drift away from the declared one.
- **`source_attributes`** (jsonb, on both the coefficient and the document) stores source-specific fields that have no column, verbatim. Examples are slump, SCM %, production route, biogenic carbon content and an LCI process's system model. This keeps the core schema small without losing information.
- **`status`** is `active`, `superseded` or `withdrawn`. Rows are never deleted when a source is updated.

**`carbon_coefficient_module`**: one row per module covered. For example, `A1-A3` is stored as the three rows `A1`, `A2` and `A3`. It is a join table, not a text field, so that queries such as "coefficients that cover A1–A3 exactly" or "anything that includes D" are straightforward.

### 3.4 Read view

`v_coefficient` joins everything into one flat row per coefficient. Its columns match the brief's field list, plus the derived fields `is_australian`, `source_priority` and `is_within_validity`. It contains no selection policy. The public API serves a similar view, `api_v1.datasets` ([api.md](api.md)), and choosing one dataset is the job of the selection engine ([selection-rules.md](selection-rules.md)).

## 4. Relationships and cardinality

| Relationship | Cardinality | Notes |
|---|---|---|
| category → category | 1 : 0..n | Self-referencing tree |
| category → material | 1 : 0..n | Each material is in exactly one category |
| material → product | 1 : 0..n | A product is an instance of one material |
| manufacturer → product | 1 : 0..n | |
| material → coefficient | 1 : 0..n | **Multiple coefficients per material**, the core requirement |
| product → coefficient | 0..1 : 0..n | NULL for industry-average or generic data |
| source_type → data_source | 1 : 0..n | Gives the priority rank |
| data_source → source_document | 1 : 0..n | One row per EPD, PCF, or database release |
| source_document → coefficient | 1 : 1..n | One EPD can cover several products, indicators and modules |
| coefficient → module | 1 : 1..n | Via `carbon_coefficient_module` |

## 5. JSON examples, one per entity

The examples below are taken from `sample_data/sample_registry.json`. Together they follow a single record: an EPD for an EAF reinforcing bar.

**material_category**
```json
{ "id": "metals.steel", "parent_id": "metals", "name": "Steel", "description": null }
```

**material**
```json
{
  "id": "steel-reinforcing-bar",
  "name": "Steel reinforcing bar",
  "category_id": "metals.steel",
  "functional_unit": "kg",
  "description": "Deformed reinforcing bar to AS/NZS 4671, e.g. D500N."
}
```

**manufacturer**
```json
{ "id": "mfr-example-reo", "name": "Example Reinforcing Pty Ltd", "abn": null, "country_code": "AU", "website": null }
```

**product**
```json
{
  "id": "prd-reo-d500n",
  "material_id": "steel-reinforcing-bar",
  "manufacturer_id": "mfr-example-reo",
  "name": "D500N reinforcing bar (EAF route)",
  "product_code": "D500N",
  "description": null
}
```

**source_type** (reference data)
```json
{ "code": "EPD", "name": "Environmental Product Declaration", "priority_rank": 1,
  "description": "Verified product declaration to ISO 14025 and EN 15804 / ISO 21930, e.g. registered with EPD Australasia." }
```

**data_source**
```json
{
  "id": "epd-australasia",
  "source_type": "EPD",
  "name": "EPD Australasia",
  "publisher": "EPD Australasia Ltd",
  "url": "https://epd-australasia.com",
  "licence": "Public EPDs, compiled with provenance and links. EPD Australasia Terms of Service (22 October 2025): IP stays with the EPD owner; reproduction of EPDs needs the owner's consent (cl. 3.2). Connecting tools follow these terms for their own use.",
  "redistribution": "allowed",
  "attribution": "Source: EPD Australasia (epd-australasia.com)",
  "notes": "Documents are linked, never hosted."
}
```

**source_document**
```json
{
  "id": "doc-epd-0004",
  "data_source_id": "epd-australasia",
  "external_id": "EPD-EXAMPLE-0004",
  "title": "EPD: Example Reinforcing D500N bar",
  "version": "1.0",
  "standard": "EN 15804:2012+A2:2019",
  "pcr": "PCR 2019:14 Construction products",
  "third_party_verified": true,
  "publication_date": "2025-02-10",
  "valid_from": "2025-02-10",
  "valid_until": "2030-02-09",
  "url": "https://example.org/registry-sample/EPD-EXAMPLE-0004",
  "retrieved_at": "2026-12-01T00:00:00+00:00",
  "source_attributes": { "production_route": "EAF", "recycled_content_pct": 95 },
  "notes": "ILLUSTRATIVE SAMPLE: not a real published document. Values are indicative only."
}
```

**carbon_coefficient** (in the JSON file, its modules are embedded as `modules`. In SQL, they are stored as rows of `carbon_coefficient_module`.)
```json
{
  "id": "coef-0007",
  "material_id": "steel-reinforcing-bar",
  "product_id": "prd-reo-d500n",
  "source_document_id": "doc-epd-0004",
  "source_record_id": "Table 3, D500N bar",
  "source_record_name": "D500N reinforcing bar",
  "source_url": null,
  "geography_code": "AU",
  "gwp_indicator": "GWP-total",
  "characterisation_method": "EF 3.1 (EN 15804+A2)",
  "system_boundary": "cradle-to-gate",
  "data_specificity": "product",
  "declared_value": 1.24,
  "declared_value_unit": "tCO2e",
  "declared_quantity": 1,
  "declared_unit": "t",
  "gwp_value": 1.24,
  "unit": "kg",
  "normalisation_factor": 0.001,
  "normalisation_note": "Declared as tCO2e per tonne; x1,000 then divided by 1,000.",
  "status": "active",
  "source_attributes": {},
  "modules": ["A1", "A2", "A3"]
}
```

**carbon_coefficient_module**
```json
[
  { "coefficient_id": "coef-0007", "module_code": "A1" },
  { "coefficient_id": "coef-0007", "module_code": "A2" },
  { "coefficient_id": "coef-0007", "module_code": "A3" }
]
```

**geography**, **lifecycle_module**, **gwp_indicator** (reference data)
```json
{ "code": "AU-VIC", "name": "Victoria", "parent_code": "AU", "is_australian": true }
{ "code": "A1", "stage": "Product", "name": "Raw material supply", "sort_order": 1 }
{ "code": "GWP-GHG", "name": "Global warming potential, GHG (biogenic CO2 excluded)", "includes_biogenic": false,
  "description": "IPCC GWP100 with biogenic CO2 characterised as zero. Typical of PCFs and LCI database results." }
```

## 6. Sample dataset (24 records)

The dataset has 15 materials and 24 coefficients from all five source types: 12 EPD, 2 PCF, 4 NABERS, 4 AusLCI and 2 custom. All values are A1–A3 and cradle-to-gate except record 23 (C1–C4, end of life).

| # | Material | Product / manufacturer | GWP | Indicator | Geo | Source | Version | Valid until |
|---|---|---|---|---|---|---|---|---|
| 01 | Ready-mix concrete, 32 MPa | N32 standard mix / Example Readymix | 339 kgCO2e/m3 | GWP-total | AU-VIC | EPD EPD-EXAMPLE-0001 | 1.1 | 2029-03-14 |
| 02 | Ready-mix concrete, 32 MPa | N32 low-carbon mix (40% SCM) / Example Readymix | 241 kgCO2e/m3 | GWP-total | AU-VIC | EPD EPD-EXAMPLE-0001 | 1.1 | 2029-03-14 |
| 03 | Ready-mix concrete, 32 MPa | — (industry average) | 364 kgCO2e/m3 | GWP-total | AU | NABERS | 2025.1 | — |
| 04 | Ready-mix concrete, 40 MPa | N40 standard mix / Example Readymix | 398 kgCO2e/m3 | GWP-total | AU-NSW | EPD EPD-EXAMPLE-0002 | 1.0 | 2030-06-01 |
| 05 | GP cement | GP cement, bulk / Example Cement | 0.862 kgCO2e/kg | GWP-total | AU | EPD EPD-EXAMPLE-0003 | 2.0 | 2028-11-19 |
| 06 | GP cement | — (generic) | 0.914 kgCO2e/kg | GWP-total | RoW | Custom | 2026.1 | — |
| 07 | Steel reinforcing bar | D500N (EAF) / Example Reinforcing | 1.24 kgCO2e/kg | GWP-total | AU | EPD EPD-EXAMPLE-0004 | 1.0 | 2030-02-09 |
| 08 | Steel reinforcing bar | — (industry average) | 1.52 kgCO2e/kg | GWP-GHG | AU | AusLCI | 1.42 | — |
| 09 | Structural steel, hot-rolled | Hot-rolled sections / Example Steel Co | 2.63 kgCO2e/kg | GWP (EN 15804+A1) | AU | EPD EPD-EXAMPLE-0005 | 1.0 | 2027-02-27 |
| 10 | Steel sheet, coated and painted | 0.42 mm BMT sheet / Example Steel Co | 2.98 kgCO2e/kg | GWP-GHG | AU | PCF PCF-EXAMPLE-0001 | 2025 | 2027-07-31 |
| 11 | Aluminium extrusion | — (industry average) | 14.8 kgCO2e/kg | GWP-total | AU | NABERS | 2025.1 | — |
| 12 | Aluminium extrusion | — (generic) | 10.9 kgCO2e/kg | GWP-total | GLO | Custom | 2026.1 | — |
| 13 | Clay brick, fired | Standard brick / Example Clay Products | 0.22 kgCO2e/kg | GWP-total | AU-VIC | EPD EPD-EXAMPLE-0006 | 1.0 | **2026-06-30 (expired)** |
| 14 | Concrete masonry block | — (industry average) | 0.118 kgCO2e/kg | GWP-GHG | AU | AusLCI | 1.42 | — |
| 15 | Plasterboard, 10 mm | Standard 10 mm / Example Gypsum | 2.36 kgCO2e/m2 | GWP-total | AU | EPD EPD-EXAMPLE-0007 | 1.2 | 2029-09-29 |
| 16 | Float glass, clear | — (industry average) | 1.36 kgCO2e/kg | GWP-total | AU | NABERS | 2025.1 | — |
| 17 | Glasswool batt, R2.5 | Wall batt R2.5 / Example Insulation | 1.52 kgCO2e/m2 | GWP-GHG | AU | PCF PCF-EXAMPLE-0002 | 1.0 | 2029-01-19 |
| 18 | Sawn softwood, kiln-dried | — (industry average) | 128 kgCO2e/m3 | GWP-GHG | AU | AusLCI | 1.42 | — |
| 19 | Glulam | GL18 glulam / Example Engineered Timber | −598 kgCO2e/m3 | GWP-total | AU | EPD EPD-EXAMPLE-0008 | 1.0 | 2030-04-13 |
| 20 | Asphalt, dense graded | — (industry average) | 0.052 kgCO2e/kg | GWP-GHG | AU | AusLCI | 1.42 | — |
| 21 | Ready-mix concrete, 32 MPa | EnviroMix N32 / Example Concrete Co | 305 kgCO2e/m3 | GWP-total | AU-VIC | EPD EPD-EXAMPLE-0009 | 1.0 | 2031-02-15 |
| 22 | Clay brick, fired | — (industry average) | 0.24 kgCO2e/kg | GWP-total | AU | NABERS | 2025.1 | — |
| 23 | Plasterboard, 10 mm | Standard 10 mm / Example Gypsum | 0.31 kgCO2e/m2 (C1–C4) | GWP-total | AU | EPD EPD-EXAMPLE-0007 | 1.2 | 2029-09-29 |
| 24 | Steel reinforcing bar | D500N (EAF) / Example Reinforcing | 1.22 kgCO2e/kg | GWP-GHG | AU | EPD EPD-EXAMPLE-0004 | 1.0 | 2030-02-09 |

Some records were included to exercise particular parts of the model:

- **Several coefficients for one material.** 32 MPa concrete has three Victorian product EPDs from two manufacturers and a NABERS average (01–03, 21). Rebar (07, 08, 24), cement (05–06), aluminium (11–12), brick (13, 22) and plasterboard (15, 23) also have more than one.
- **One document, several records.** EPD-EXAMPLE-0004 gives rebar's GWP-total (07) and GWP-GHG (24); EPD-EXAMPLE-0007 gives plasterboard's A1–A3 (15) and C1–C4 (23) values.
- **Fallback data.** The custom records 06 and 12 are international generic values that sit next to Australian data for the same material. They show the case that the selection rule must rank last.
- **Normalisation.** Record 05 is declared per tonne. Record 07 is declared in tCO2e per tonne. Record 13 is declared per brick and converted using the brick's 3.5 kg mass. Record 20 is declared per tonne.
- **Indicators that cannot be compared.** Record 09 is an EN 15804+A1 `GWP` value. Records 08, 10, 14, 17, 18 and 20 are `GWP-GHG`, which excludes biogenic carbon. Record 19 is `GWP-total` and is negative because it counts the biogenic carbon stored in the timber.
- **Validity.** Record 13's EPD expired on 30 June 2026, so `is_within_validity` is false in `v_coefficient`. The record is kept, not deleted, and the selection engine falls back to the NABERS value (22) for later dates.

The worked examples in [selection-rules.md §8](selection-rules.md#8-worked-examples) show which record is selected in each situation.

## 7. Selecting a coefficient

The schema stores every record and contains no selection policy. Choosing one coefficient for a project (compatibility checks for indicator, modules, validity date and geography, then ranking by geography, source priority and value, with an optional designer's choice of product) is done by the selection engine, a separate set of read-only database functions added in stage 3.

The rules, their rationale and worked examples on this sample data are in **[selection-rules.md](selection-rules.md)**. The API that serves them is described in [api.md](api.md).

## 8. Assumptions

1. **PostgreSQL** is the target, hosted on Supabase (jsonb, composite foreign keys, `DISTINCT ON`, `LATERAL`). The model itself is plain relational and can be ported to other databases.
2. **GWP only.** One coefficient is one indicator for one set of modules. If an EPD reports GWP-total, GWP-fossil and GWP-biogenic for A1–A3, C3 and D, that produces several coefficient rows from one document, not extra columns.
3. **Normalised units are kg, m³ and m²**, and each material has exactly one. Materials whose natural unit is per metre (pipe, cable) or per item (doors, units) are out of scope until that list is extended. Adding a unit means changing two CHECK constraints.
4. **Value units are kgCO2e (normalised) and kgCO2e or tCO2e (declared).**
5. **Thickness and performance belong to the material's identity for area-based materials.** "Plasterboard, 10 mm" and "Glasswool batt, R2.5" are separate materials from a 13 mm board or an R4.0 batt. This keeps every m² value comparable, at the cost of more material rows.
6. **A product maps to exactly one material.** Composite products such as sandwich panels are treated as their own material.
7. **Validity is a property of the source document.** A database release has no expiry (`valid_until` is NULL). Its age is shown by `publication_date`.
8. **Geography** uses ISO 3166-1 and 3166-2 codes (`AU`, `AU-NSW`) plus the LCA conventions `GLO` and `RoW`. A state-level record is Australian data.
9. **Identifiers** are text. Materials and reference rows use readable slugs, which act as a public contract. Coefficients and documents should use UUIDv7 in production. The sample uses short ids.
10. **The priority order** EPD > PCF > NABERS > AusLCI > custom is the project's chosen order and is stored as data in `source_type.priority_rank`. Changing it requires no schema change.

## 9. Limitations and risks

- **Licensing is the largest risk for an open registry.** AusLCI, NABERS and individual EPD and PCF owners each have their own terms. Custom fallback values are the registry's own curation, but a value derived from another source still carries that source's terms. The registry compiles values with their provenance, licence summary and attribution; tools that connect to it are responsible for following each publisher's terms in their own use. The `redistribution` flag is enforced: the API withholds values from `restricted` and `unknown` sources and publishes only a reference (stage 5). Each source's terms and classification are in the [source register](licensing/source-register.md).
- **Custom data has the weakest provenance.** It is not third-party verified. Each custom value must record its basis in `source_attributes` (the publication or method it came from), and it should only be used as a fallback.
- **Indicators are not comparable across standards.** EN 15804+A1 `GWP`, +A2 `GWP-total` and ISO 14067 / LCI `GWP-GHG` handle biogenic carbon differently, and the differences are large for timber. The model labels each value but does not convert between them, and it should not.
- **Characterisation versions differ.** IPCC AR5 and AR6 factors, and EF 3.0 and 3.1, give slightly different numbers. `characterisation_method` is free text in the MVP. It should become a lookup table once real data shows which values occur.
- **Normalisation adds assumptions.** Converting per-brick or per-m² values to per-kg depends on mass or density figures, which may come from the source or be assumed. Each conversion is recorded in `normalisation_note`, but its accuracy is not checked.
- **Industry averages can overlap.** NABERS factors are partly built from EPDs and AusLCI, so averaging across sources would count the same data more than once. Consumers should select one coefficient, not average several.
- **Comparability is not automatic.** Two A1–A3 values can still differ in allocation rules, cut-off rules or the electricity grid modelled. Those details survive only in `source_attributes` and in the source document.
- **The material taxonomy is a seed list.** The 20-category tree is not a complete classification of construction products. Mappings to Uniclass, NATSPEC, IFC classes or NRM elements are left for later (a `material_classification(material_id, scheme, code)` table).
- **Data quality is recorded only roughly.** `data_specificity` and `third_party_verified` are the only quality signals. There is no pedigree matrix or uncertainty range yet.
- **History is kept, not overwritten.** Since stage 7, published values are never overwritten or deleted.
  - A correction is a new coefficient that supersedes the old one (`superseded_by`, `status_reason`, `status_changed_at`). A withdrawal only changes the status, with a reason.
  - Every change is in an append-only change log, with who, when and why. It is public through `/datasets/{id}/history`.
  - The private `ingestion` schema records each import run, the files it retrieved (location and SHA-256) and who approved it ([ingestion.md](ingestion.md), [administration.md](administration.md)).
  - The registry's own transcription check is kept in `coefficient_verification`, separate from the source's third-party verification.
- **The sample data is fictional** in its names, ids and URLs, and indicative in its values. The AusLCI and NABERS release versions are placeholders.
