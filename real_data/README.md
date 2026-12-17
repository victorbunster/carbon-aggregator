# Real dataset

`registry.json` is the registry's curated **real** data: values transcribed by hand from published sources. It has the same structure as the illustrative [sample_data/sample_registry.json](../sample_data/sample_registry.json), plus a `verification` record. It is loaded only into production ([docs/production.md](../docs/production.md)), never mixed with the sample.

> **Status (17 December 2026): 229 coefficients for 61 materials**, transcribed and checked twice: 46 from the NABERS National Material Emission Factors Database v2026.3, 141 from the AusLCI V48 carbon emission factors (47 processes, three indicators each; 43 of them from the full-precision construction spreadsheet), 32 from 15 EPDs published through EPD Australasia (16 products from 13 manufacturers) and 10 from product carbon footprints (PCFs) verified and published by Rebuilt. All six sources are `allowed`. See the [source register](../docs/licensing/source-register.md).

## NABERS NMEF v2026.3

**What was transcribed.** From sheet "Emission Factors database", column H, "Default (uncertainty adjusted)", the factor the file recommends, for 46 material categories: in-situ concrete by strength band and shotcrete, precast panels and hollow-core slabs, concrete and AAC block, clay brick, stone, reinforcing, structural, galvanised, painted, cold-rolled and stainless steel, steel sheet, aluminium sheet and extrusions, sawn and engineered timber, glass, plasterboard, fibre cement board, GRC, roof tiles, fill materials and asphalt. Not transcribed: the category maximum, minimum and average; rows that repeat another category's values under a different heading (for example kerb, concrete brick, timber cladding); and assemblies and building systems (windows, doors, curtain walls, wall and ceiling systems, floors, lifts, escalators, MEP).

**Mapping decisions.**

- **Materials.** Each NABERS category becomes one material, named after it; the NABERS description is copied into the material's description and the NABERS type and category into each coefficient's `source_record_name`. Concrete materials are strength bands, as in NABERS (for example `concrete-in-situ-25-32mpa`, over 25 to 32 MPa); an EPD for a 32 MPa mix maps to that band.
- **Units.** Values declared per m³, m² or kg are kept in that unit. Values declared per tonne are normalised to per kg (`normalisation_factor` 0.001); the per-kg value equals the file's column L, which the check confirms.
- **Indicator: `GWP-GHG`.** The file reports upfront carbon *emissions* and, separately, upfront carbon *storage* (biogenic carbon). The emissions exclude biogenic carbon, so they are recorded as `GWP-GHG` (biogenic CO₂ excluded), not `GWP-total`. A request for `GWP-total` therefore does not select them. This should be confirmed against the NABERS technical workbook's methodology when it is reviewed.
- **Scope and specificity.** Modules A1–A3 (cradle to gate), geography `AU`, `data_specificity` `generic` (a conservative default, not an average). Valid from the publication date in the file (9 October 2026; the web page shows 8 October), with no end date: the next release will supersede it.
- **Kept with each coefficient** in `source_attributes`: the data quality rating, uncertainty adjustment, per-kg default value, average biogenic storage, conversion factor, weighted-average flag and the NABERS note, if any.

**How it was checked.** Pass one: the values were typed from a text dump of the sheet; names and descriptions were copied from the cells. Pass two: [scripts/verify_nabers_nmef.py](../scripts/verify_nabers_nmef.py) re-reads each cited cell from the file and compares it with every transcribed field (all 46 match). Anyone can repeat the second pass: download the file from the URL in the source document and run the script; it refuses a file whose SHA-256 differs from the one recorded. Both passes were done by Claude (an AI assistant), as recorded in `verification`.

## AusLCI V48

**Sources.** Two source documents from the same release (V48, May 2026):

- the **construction spreadsheet** (`AusLCI_CF_V48_Construction.xlsx`, sheet "CF Emissions - Construction"), downloaded with a free AusLCI account, which gives values to 3 significant figures: 43 processes, 129 coefficients;
- the public **[browse table](https://www.auslci.com.au/emission-factors/browse/)**, which shows values to 2 decimal places, for 4 processes that are not in the construction spreadsheet: clinker, silica fume, hardwood poles and softwood pole (12 coefficients). They can be replaced from the general V48 spreadsheet, which also needs an account.

**What was transcribed:** 10 asphalt mixes, 15 ready-mix concretes (20 to 50 MPa, plain and with 30% GGBFS or fly ash), general purpose and ordinary portland cement (at plant, Australian average, imported clinker), GGBFS, plaster, 10 mm plasterboard, HDPE (three processes), LDPE, LLDPE, polypropylene, expanded vermiculite, recycled aggregate and steel recovered from concrete recycling (from the spreadsheet); clinker, silica fume and poles (from the browse table).

**Not transcribed:** unallocated or allocation processes (products from concrete recycling, brick rubble and concrete recycling, blast furnace slag allocation, hardwood and softwood timber production); logs and woodchips; plasterboard "at regional store", fly ash "delivered to plant" and waste fuels "delivered to plant" (they include distribution); clinker made in China or Japan (no geography codes for them); and energy, fuels, water, transport, waste treatment, agricultural and chemical processes.

**Mapping decisions.**

- **Three coefficients per process**, one for each whole-carbon method: CN (carbon neutrality) → `GWP-GHG` (biogenic CO₂ excluded, biogenic methane included), total → `GWP-total`, fossil → `GWP-fossil`. The biogenic and land use change values are kept in each coefficient's `source_attributes`. GWP factors are IPCC AR5, consistent with the National Greenhouse Accounts. Infrastructure is excluded (Details sheet, note 6).
- **Materials.** Concrete mixes map to the NABERS strength bands (20 MPa → over 10 to 20 MPa, 25 → over 20 to 25, 32 → over 25 to 32, 40 → over 32 to 40, 50 → over 40 to 50), so both sources sit under one material; for `GWP-GHG`, NABERS outranks AusLCI in the source priority. Asphalt mixes map to the NABERS `asphalt` material and recycled aggregate to `aggregate-recycled-fill`. Other processes get new materials (cements, clinker, SCMs, plaster, 10 mm plasterboard, plastics, poles, vermiculite, recycled steel). Variants of one material (for example three general purpose cements) are separate coefficients; the selection engine picks the highest, as for product EPDs.
- **Scope.** Modules A1–A3, geography `AU`, `data_specificity` `industry-average`, values in the process's own unit (kg, m³ or m²). The release is dated only "May 2026", so no publication or validity date is recorded.
- **Published as is.** Expanded vermiculite is listed with negative values (−1.85 kgCO₂e/kg for all three methods); it is transcribed as published.

**How it was checked.** Pass one: values typed from a text dump of the spreadsheet (and, for the four browse-table processes, from the text of the table). Pass two: [scripts/verify_auslci_spreadsheet.py](../scripts/verify_auslci_spreadsheet.py) re-reads each cited row of the spreadsheet and compares it with every transcribed field (all 129 match; it refuses a file whose SHA-256 differs from the one recorded), and [scripts/verify_auslci_browse.py](../scripts/verify_auslci_browse.py) does the same for the four processes from the browse table (all 12 match). Both passes were done by Claude (an AI assistant), as recorded in `verification`.

## EPD Australasia: first sample of 15 EPDs

**What was transcribed.** A representative sample of current EPDs, one or two per main material, downloaded from epd-australasia.com on 17 December 2026 (the file names and SHA-256 hashes are in each source document's `source_attributes`; the files are not kept in the repository):

| Material | EPD | Product | GWP-total, A1-A3 | GWP-GHG, A1-A3 |
|---|---|---|---|---|
| Concrete over 32 to 40 MPa | EPD-IES-0029539:001, Heidelberg Materials | GE402BVMZ 40 MPa (NSW) | 255 kgCO₂e/m³ | 255 |
| Concrete over 40 to 50 MPa | EPD-IES-0029540:001, Heidelberg Materials | GE502BYE0 50 MPa (NSW) | 257 kgCO₂e/m³ | 257 |
| Concrete over 40 to 50 MPa | EPD-IES-0029980:001, Holcim | SP5501PSW 50 MPa precast mix (SA) | 363.8 kgCO₂e/m³ | 363.8 |
| Reinforcing steel | EPD-IES-0025330:002, InfraBuild | Reinforcing bar 500N | 1,060 kgCO₂e/t | 1,060 |
| Hot-rolled structural steel | EPD-IES-0032245:001, OneSteel | Hot rolled structural and rail | 3,310 kgCO₂e/t | 3,310 |
| Painted steel sheet | S-P-00999, BlueScope | COLORBOND XRW 0.42 mm | 12.0 kgCO₂e/m² | 11.7 |
| Uncoated aluminium extrusion | EPD-IES-0031050:001, Capral | LocAl - AB mill finish | 12 kgCO₂e/kg | 13 |
| General purpose cement | EPD-IES-0035080:001, Boral | Victoria GP cement | 901 kgCO₂e/t | 901 |
| Plasterboard | EPD-IES-0015425:001, CSR | Gyprock Standard 13 mm | 2.06 kgCO₂e/m² | 2.59 |
| Softwood | S-P-07431, Timberlink | Untreated structural | −711 kgCO₂e/m³ | 126 |
| Hardwood GLT | EPD-IES-0018032:001, Australian Sustainable Hardwoods | MASSLAM SL35 / 45 | −748 kgCO₂e/m³ | 348 |
| Clay brick | EPD-IES-0010936:002, Brickworks | Wollert plant (VIC) | 181 kgCO₂e/t | 182 |
| Clay brick | EPD-IES-0010932:002, Brickworks | Horsley Park Plant 1 (NSW) | 193 kgCO₂e/t | 192 |
| Concrete block | S-P-05517, Adbri | Campbellfield (VIC) | 111.72 kgCO₂e/t | 108.46 |
| Concrete block | S-P-05517, Adbri | Stapylton (QLD) | 140.88 kgCO₂e/t | 138.59 |
| Fibre cement board | S-P-02052, James Hardie | Villaboard Lining 9 mm | 7.84 kgCO₂e/m² | 8.52 |

**Not found or not used.** No float glass EPD was found on EPD Australasia; the XLam CLT EPD has expired; Hebel's EPDs cover panels rather than blocks. Where an EPD gives other products only as conversion factors (Gyprock), the derived values are not calculated.

**Mapping decisions.**

- **Two coefficients per product:** `GWP-total` and `GWP-GHG`, A1-A3, as declared. `GWP-GHG` takes the indicator the EPD labels GWP-GHG (PCR 2019:14: GWP-total without biogenic CO₂). Where the EPD also reports GWP-GHG with IPCC AR5 factors (the basis of NABERS, AusLCI and Australia's national accounts), that value is kept in `source_attributes.gwp_ghg_ipcc_ar5_kgco2e`. Timberlink's GWP-GHG is itself labelled as IPCC AR5.
- **Timber:** `GWP-total` includes the carbon stored in the wood, so it is negative; `GWP-GHG` excludes it.
- **Units:** values per tonne are normalised to per kg (factor 0.001); per m³ and per m² values are used as published.
- **Geography** is the EPD's declared scope: a state code where the EPD reports results for a state or region (Heidelberg NSW, Holcim SA, Adbri per plant), `AU` otherwise.
- **Specificity:** `product` for a single declared product; `manufacturer-average` where the EPD averages a product group or a plant's output (Capral, Brickworks, Adbri).
- **Dates:** `publication_date` is the date of the version transcribed; `valid_from` and `valid_until` are the stated validity period. Several EPDs are project-specific or version updates; the source document's `notes` say so.
- **Selection:** under rule 1.1, an applicable EPD outranks NABERS and AusLCI for the same material and indicator, so these EPDs become the default factor for their materials where their geography applies. Where there are several, the default is the highest value; a designer can choose another product.

**How it was checked.** Pass one: values read from a text dump (`pdftotext -raw`) of each PDF, which keeps each row label with its own numbers. Pass two: [scripts/verify_epds.py](../scripts/verify_epds.py) refuses a file whose SHA-256 differs from the one recorded, checks the registration number and expiry date in the PDF, and for each value re-reads the cited page, checks that the cited context is on it, finds the row label and takes the A1-A3 number at the cited position; it compares that with `declared_value`, `gwp_value` and any AR5 value (all 32 match; it caught five planted errors in a copy). Both passes were done by Claude (an AI assistant), as recorded in `verification`.

## Rebuilt PCFs: first sample of 10

**What was transcribed.** Product carbon footprints prepared by the manufacturer in Rebuilt's tool to ISO 14067, verified by Rebuilt's LCA reviewers (ISO 14064-3, limited assurance) and published on the public [Rebuilt marketplace](https://rebuilt.eco/products). The reports were downloaded on 17 December 2026; their file names and SHA-256 hashes are in each source document's `source_attributes`, and the files are not kept in the repository. A scan of the concrete, steel, timber, insulation, wall, roofing and glazing categories found Rebuilt's verified PCFs to be mostly masonry, so the sample is too:

| Material | Manufacturer | Product | GWP-fossil, A1-A3 |
|---|---|---|---|
| Clay brick | Littlehampton Clay Bricks and Pavers (SA) | Bricks and pavers, plant average | 38.41 kgCO₂e/t |
| Clay brick | Selkirk (VIC) | Rebellion Red clay brick | 196.80 kgCO₂e/t |
| Clay brick | Krause Bricks (VIC) | Emperor brick | 343.67 kgCO₂e/t |
| Concrete block | Baines Masonry Blocks (NSW) | All products, average | 160.02 kgCO₂e/t |
| Concrete block | National Masonry (VIC) | 20.42UNV structural block | 145.04 kgCO₂e/t |
| Concrete block | BCP Building Products (NSW) | Grey Block | 0.14 kgCO₂e/kg |
| Concrete block | Island Block & Paving (WA, as stated) | Natural Grey block range | 104.15 kgCO₂e/t |
| Concrete block | Midland Brick (WA) | Recycled Blokstone | 100.92 kgCO₂e/t |
| Concrete block | Cowra Concrete Products (NSW) | Full-factory average | 203.43 kgCO₂e/t |
| LVL | Crafted Hardwoods (SA) | Blackbutt engineered hardwood | 471.60 kgCO₂e/m³ |

**Left out.** Novus Precast "Aptus Systems" is a steel coupler for precast elements, not a concrete product. Natural Brick "Lutyens" is an unfired brick of cement, sand, fly ash and wood chip, which is not a clay brick. Marketplace listings backed by an EPD rather than a Rebuilt PCF (for example Capral, OneSteel and BGC) are not PCFs.

**Mapping decisions.**

- **One coefficient per product, `GWP-fossil`.** The report's headline result is "Total upfront carbon (Fossil) (A1-A3)", which is what is transcribed. The report gives the fossil, biogenic, land-use and total results per stage (A1, A2, A3) but no single A1-A3 `GWP-total`, so the per-stage rows are kept as printed in `source_attributes` and no total is derived. As a result these PCFs are candidates only for `GWP-fossil` requests; `GWP-GHG` and `GWP-total` requests are still answered by the EPDs, NABERS and AusLCI.
- **Geography `AU`:** the reports' scope is "production in Australia" or not stated; the plant is kept in `source_attributes`.
- **Specificity:** `product` for a single product; `manufacturer-average` for plant, range or full-factory averages (Littlehampton, Baines, Island Block, Cowra).
- **Crafted Hardwoods Blackbutt** is made of veneers bonded into billets and is mapped to LVL, the closest registry material.
- **Identifiers:** Rebuilt reports carry no registration number, so `external_id` is the report's file id and `version` is the publication date. Each value links to its Rebuilt product page.

**How it was checked.** Pass one: values read from a text dump (`pdftotext -raw`) of each report. Pass two: [scripts/verify_pcfs.py](../scripts/verify_pcfs.py) refuses a file whose SHA-256 differs from the one recorded, checks the product, declaration owner, PCR, publication and expiry dates in the PDF, and re-reads the headline value with its declared unit and the per-stage table; it also checks that `gwp_value` follows from `declared_value` (all 10 match; it caught five planted errors in a copy). Both passes were done by Claude (an AI assistant), as recorded in `verification`.

## Rules

1. **Only sources classified `allowed`** in the [source register](../docs/licensing/source-register.md) may supply values. The check refuses anything else.
2. **Nothing fictional.** No sample records, example manufacturers or example URLs. Ids must not clash with the sample's.
3. **Transcribe exactly.** Copy the value as published into `declared_value`, `declared_value_unit`, `declared_quantity` and `declared_unit`, and compute `gwp_value` with the normalisation rule in [docs/data-model.md](../docs/data-model.md) (`gwp_value = declared_value × (1000 if tCO2e) ÷ declared_quantity × normalisation_factor`). Explain any conversion in `normalisation_note`.
4. **Full provenance.** Each source document needs its identifier (`external_id`), `version`, `publication_date`, validity dates, `url` and `retrieved_at`. Each coefficient needs a precise `source_record_id`: table, row or page (for example `Sheet "Emission factors", row 42` or `Table 5, p. 12`).
5. **Ids** for documents and coefficients are UUIDs (UUIDv7 preferred).
6. **Check twice.** After transcribing, check every field of every record against the source document a second time, and record it.

## The verification record

One entry per coefficient in `verification`:

```json
{
  "coefficient_id": "0193f0a0-…",
  "transcribed_by": "Name or tool",
  "transcribed_on": "2026-12-18",
  "checked_by": "Name or tool",
  "checked_on": "2026-12-18",
  "checked_against": "NABERS NMEF v2026.3, sheet \"Emission factors\", row 42",
  "result": "match",
  "notes": null
}
```

- `checked_by` records who did the second check. It may be the same person or tool as the transcriber, but the second pass must be a separate reading of the source; record it truthfully (for example `Claude (AI assistant), second pass`).
- `result` must be `match`. If the check finds a difference, correct the record and check it again.
- The verification record stays in this file and is published with the repository; it is not loaded into the database.

## Adding records

1. Confirm the source is `allowed` in the register and in `data_source` here (if a source has just been reclassified, update both, with the date and reason in the register).
2. Add the materials and categories needed (document mapping decisions in `notes` or the `description`), the source document, the coefficients and their verification entries.
3. Check and build:

   ```sh
   python tests/check_real_data.py
   python scripts/build_real_data_sql.py     # rewrites supabase/real_data.sql
   ```

4. Load it into a local production-like database (migrations plus `supabase/real_data.sql`, no seed) and run `tests/real_data_tests.sql`; look at the result through `api_v1`.
5. Commit `registry.json` and `supabase/real_data.sql` together. CI fails if they differ or if any check fails.
