# Selection rules (rule version 1.1)

A material usually has several carbon datasets: product EPDs, an industry average, a database value, perhaps an international fallback. A calculator needs **one** value for a given project. This document defines how the registry chooses it.

The rules are implemented once, in the database, in [supabase/migrations/20261217000300_create_selection_engine.sql](../supabase/migrations/20261217000300_create_selection_engine.sql) (version 1.0), updated by [20261217000500_enforce_publication_rules.sql](../supabase/migrations/20261217000500_enforce_publication_rules.sql) (version 1.1). The API's `factor` endpoint, the product list and the demo all call the same functions, so they cannot disagree. Selection only reads data: it never changes a dataset.

| Function | Returns |
|---|---|
| `selection.select_coefficient(...)` | The selected dataset and an explanation (JSON). The API exposes it as `GET /materials/{id}/factor`. |
| `selection.candidates(...)` | Every dataset of the material, with whether it is eligible, why not, and its rank. The API exposes the product-specific rows as `GET /materials/{id}/products`. |
| `selection.rule_version()` | `'1.1'` |

The `selection` schema is internal: the public API role can only reach it through the `api_v1` functions ([api.md](api.md)).

---

## 1. The request

| Parameter | Default | Meaning |
|---|---|---|
| `material_id` | required | The generic material, e.g. `concrete-ready-mix-32mpa` |
| `location` | `AU` | Where the project is: `AU` or a state or territory (`AU-VIC`, `AU-NSW`, …) |
| `assessment_date` | today | The date the value must be valid on |
| `indicator` | `GWP-total` | The GWP indicator required |
| `modules` | `A1-A3` | The life-cycle modules required, e.g. `A1-A3`, `C1-C4` or `A1-A3,D` |
| `allow_non_australian` | `true` | Whether international data (`GLO`, `RoW`) may be used as a fallback |
| `unit` | the material's unit | The unit to return the value in (see §5) |
| `product_id` *or* `coefficient_id` | none | The designer's choice (see §4). At most one; it must belong to the material. |

Every request is checked before selection. An unknown material, product or dataset is *not found*. Any other bad value (a location outside Australia, an unknown indicator or module, a product of another material, both choices at once, an impossible unit) is an *invalid parameter*, and the error names the parameter. Through the API these are HTTP 404 and 400.

## 2. Compatibility checks

A dataset is **eligible** only if it passes every check. Each failed check is reported by name.

| Check | Passes when | Why |
|---|---|---|
| `status` | the dataset is `active` | Superseded and withdrawn datasets are kept for history, never used. |
| `indicator` | its indicator **equals** the requested one | `GWP-total`, `GWP-GHG` and EN 15804+A1 `GWP` treat biogenic carbon differently. The registry never mixes or converts them. |
| `modules` | its module set **equals** the requested set | An A1–A3 value cannot stand in for A1–A3 + D, and C1–C4 is not a product-stage value. Order and notation do not matter: `A1-A3` = `A1,A2,A3`. |
| `not_yet_valid` | its document's `valid_from` is on or before the assessment date (or not set) | A value cannot be used before it was published. |
| `expired` | its document's `valid_until` is on or after the assessment date, **or there is no expiry date** | EPDs and PCFs expire; database releases (NABERS, AusLCI) have no expiry and their age shows in the publication date. |
| `geography` | its geography applies to the location (below) | Victorian data describes Victorian plants and grids. |
| `value_withheld` | its source's terms allow the value to be published (`data_source.redistribution` is `allowed`) | A value the registry may not show cannot be the answer it gives. See the [source register](licensing/source-register.md). |

**Geography.** A dataset applies if its geography is the project's location or one of its parents in the geography hierarchy. For a project in `AU-VIC` that is `AU-VIC` and `AU`; for a project given as `AU` it is `AU` only, because a national project cannot assume one state's data. International datasets (`GLO`, `RoW`) apply everywhere, after all Australian levels, unless `allow_non_australian` is false.

Incompatible datasets are never silently dropped: `excluded_by_reason` counts them by check, and `selection.candidates` lists each one with its reasons.

## 3. Ranking

Among eligible datasets, the first one in this order is selected:

1. **Most specific geography.** State or territory, then national (`AU`), then international (`GLO`, `RoW`).
2. **Source priority.** EPD › PCF › NABERS › AusLCI › custom.
3. **Highest value.** The most conservative figure.
4. **Newest publication.** The most recent document.
5. **Coefficient id.** So the result is always the same.

`reason.decided_by` names the step that separated the selected dataset from the next one (`geography`, `source_priority`, `highest_value`, `newest_publication` or `coefficient_id`), or `only_compatible_dataset` when there was no other.

**Why this order.**

- *Geography first.* Local data reflects the local electricity grid, supply chain and plants. A state-level AusLCI value says more about a NSW project than a national EPD does.
- *Source priority second.* Verified, product-level declarations (EPDs) are preferred to manufacturer footprints (PCFs), then curated industry averages (NABERS), then a background database (AusLCI), then the registry's own fallback values.
- *Highest value third.* When several products of the same kind qualify, the registry does not know which one will be bought. Using the highest is conservative: it does not credit a project with a low-carbon product nobody has chosen. A designer who specifies the product gets its value instead (§4).
- *Newest, then id.* Only for true ties.

**The source priority is data.** It comes from `source_type.priority_rank`. To change it, add a migration that updates that table; the rule needs no code change. Changing the order changes results, so it also needs a new rule version (§7).

## 4. Designer's choice

A designer can choose a product (`product_id`) or a specific dataset (`coefficient_id`) instead of the default:

- If the choice passes **every** compatibility check, it is used: `status` is `selected` and `selection_mode` is `designer_choice`. If a product has several compatible datasets, the ranking above picks among them. The reason names the dataset the default would have been (`default_coefficient_id`).
- If it fails any check, `status` is `incompatible_choice`, `selected` is null, and `failed_checks` lists what failed. **Nothing is substituted**: the designer asked for that product, so quietly using another would be wrong. They can change the choice or drop it.

`GET /materials/{id}/products` lists the choices: every product-specific dataset (EPD or PCF) with `is_compatible`, `exclusion_reasons`, `rank` and `is_default_selection`.

## 5. Units

Values are stored per the material's functional unit (kg, m³ or m²). A request may ask for:

- the same unit (factor 1), or
- `t` for a kg material (factor 1,000: kgCO2e per t).

Anything else, such as a value per tonne for a material measured in m³, is rejected with an error naming `unit`: converting between mass, volume and area needs a density or thickness that the registry does not hold. `unit_conversion_factor` reports the factor applied. Declared values are always returned as published, unconverted.

## 6. The result

| Field | Meaning |
|---|---|
| `status` | `selected`, `no_compatible_dataset` or `incompatible_choice` |
| `selection_mode` | `default` or `designer_choice` |
| `rule_version` | `1.1` |
| `request` | The normalised request (defaults filled in, modules expanded) |
| `selected` (API) / `coefficient_id` (engine) | The selected dataset, with all its provenance fields; null if none |
| `unit`, `unit_conversion_factor` | The unit of the returned value and the factor applied |
| `reason` | `summary` (one sentence), `decided_by`, the selected dataset's `geography_level`, `geography_code`, `source_type`, `source_priority` and `rank`, the `default_coefficient_id`, and the lists of `checks` and `ranking` steps applied |
| `compatible_alternatives` | How many other eligible datasets there were |
| `product_specific_alternatives` | How many of those are product-specific (EPD or PCF): the designer's options |
| `excluded_count`, `excluded_by_reason` | Ineligible datasets, counted by failed check (a dataset can fail several) |
| `failed_checks` | For `incompatible_choice`: each chosen dataset and the checks it failed |

Status is always returned with HTTP 200: "no compatible dataset" is a valid answer, not an error.

## 7. Rule versions

Every result carries `rule_version`. Any change that can change which dataset is selected (a new check, a different order, a new priority order) gets a new version, documented here with the date it took effect. A calculator that stores the version with its result can tell whether a later run might differ.

| Version | Date | Change |
|---|---|---|
| 1.0 | 2026-12-17 | First version |
| 1.1 | 2026-12-17 | New check `value_withheld`: datasets whose values the API withholds (sources not classified `allowed`) are never selected (stage 5). |

## 8. Worked examples

All on the illustrative sample data, assessed on 31 December 2026, with the defaults (GWP-total, A1–A3, international fallback allowed) unless stated. Each is a test in [tests/selection_tests.sql](../tests/selection_tests.sql).

| # | Request | Selected | Decided by | What it shows |
|---|---|---|---|---|
| 1 | 32 MPa concrete in `AU-VIC` | coef-0001, N32 standard mix EPD, 339 kgCO2e/m³ | highest value | Three Victorian EPDs (339, 305, 241) beat the national NABERS value (364). The highest of them is chosen, even though EnviroMix N32 (305) is newer. |
| 2 | Same, in `AU-NSW` (or `AU`) | coef-0003, NABERS, 364 | only compatible dataset | The three EPDs are for Victorian plants, so they are excluded for geography. |
| 3 | Same as 1, choosing `prd-readymix-n32-lc` | coef-0002, low-carbon mix, 241 | designer's choice | The choice is honoured; the reason names coef-0001 as the default. |
| 4 | Same as 3, in `AU-NSW` | none: `incompatible_choice` | — | The Victorian product fails the geography check, and NABERS is **not** substituted. |
| 5 | GP cement | coef-0005, Australian EPD, 0.862 kgCO2e/kg | geography | The Australian EPD beats the RoW custom fallback (0.914). With `unit=t`: 862 kgCO2e/t. |
| 6 | GP cement on 1 January 2029 | coef-0006, custom RoW, 0.914 | only compatible dataset | The EPD expired in November 2028; the fallback is used. With `allow_non_australian=false`: no compatible dataset. |
| 7 | Clay brick in `AU-VIC`, 1 January 2026 | coef-0013, Victorian EPD, 0.22 | geography | The state EPD is still valid. |
| 8 | Clay brick in `AU-VIC`, 31 December 2026 | coef-0022, NABERS, 0.24 | only compatible dataset | The EPD expired on 30 June 2026. Choosing its product gives `incompatible_choice` with `expired`. |
| 9 | Steel reinforcing bar, `GWP-GHG` | coef-0024, EPD, 1.22 | source priority | The EPD's GWP-GHG record beats AusLCI (1.52) at the same geography. With `GWP-total` the EPD's GWP-total record (coef-0007) is used. |
| 10 | Concrete masonry block | none: `no_compatible_dataset` | — | Its only dataset is `GWP-GHG`. Asking for `GWP-GHG` selects it (coef-0014). |
| 11 | Plasterboard, `C1-C4` | coef-0023, EPD end-of-life record, 0.31 kgCO2e/m² | only compatible dataset | The module set must match exactly; the A1–A3 record is excluded. `A1-A3,C1-C4` finds nothing. |
| 12 | Aluminium extrusion, choosing `coef-0012` | coef-0012, custom GLO, 10.9 | designer's choice | A designer can pick a dataset directly, even a lower-ranked one, if it is compatible. The default is NABERS (14.8). |
| 13 | Coated steel sheet, `GWP-GHG` | none: `no_compatible_dataset` | — | Its only dataset comes from a source marked restricted in the sample, so its value is withheld and not selectable (`excluded_by_reason.value_withheld` = 1). Tested in [tests/publication_tests.sql](../tests/publication_tests.sql). |

The test file also builds the cases the sample data does not contain, then rolls them back: a state AusLCI value beating a national EPD (geography), two equal NABERS values from different releases (newest publication), an exact tie (coefficient id), a superseded dataset (status), a document not yet valid on the date, and a changed source priority order.

## 9. Limits of rule 1.1

- **No indicator or module substitution.** If the exact indicator and modules are not available, nothing is selected. This is deliberate. A later rule could offer explicit, labelled fallbacks (for example A1–A3 instead of A1–A5).
- **No quality weighting** beyond source type: third-party verification, data age within a source type and representativeness are not scored.
- **The most conservative product is the default** among equally ranked product datasets. A market-weighted average or a median would need market-share data the registry does not have.
- **Location stops at state level.** There is no postcode, plant distance or grid-region matching.
- **Withheld values are skipped, not substituted.** If the only compatible dataset is withheld, the answer is `no_compatible_dataset`; the dataset still appears in `excluded_by_reason` (`value_withheld`) and in the products and datasets lists, with a link to its source.
