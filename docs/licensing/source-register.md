# Source licence register

For each data source the registry draws on, this register records the published terms and how the registry treats the source. A source's classification here is copied into `data_source.redistribution`, and the API withholds values from any source not classified **allowed** ([how it is enforced](#how-the-classification-is-enforced)).

> This register records the project's position and each publisher's published terms. It is not legal advice.

**Last full review:** 17 December 2026. Re-review each source at least yearly and whenever a new version of its data is loaded (stage 6).

## Scope

The registry covers **process-based LCA** data, in the source hierarchy of the [selection rules](../selection-rules.md): product EPDs, manufacturer PCFs, the NABERS national emission factors, AusLCI, and the registry's own generic (custom) factors.

## The project's position

Carbon Aggregator is an **aggregator**. EPDs, PCFs, the NABERS emission factors and the AusLCI emission factors are published for use by designers and the industry. The registry compiles the values from these public sources into one consistent structure, with full provenance and a link to each source document. It does not host, reproduce or redistribute the documents themselves, it never alters a declared value (normalisation is documented alongside the declared value), and it does not imply endorsement by any publisher.

**Use of the values downstream is the responsibility of the tools that connect to the aggregator.** Each dataset carries its source's `licence` summary, `attribution` text and `source_url`, so that a connecting tool can follow the publisher's terms for its own use. The terms recorded below are kept for that purpose.

## Summary

| Source | Type | Classification | Values published? | Attribution returned |
|---|---|---|---|---|
| [NABERS National Material Emission Factors Database](#1-nabers-national-material-emission-factors-database) | NABERS | **allowed** | Yes | Source: NABERS National Material Emission Factors Database (nabers.gov.au) |
| [AusLCI database and AusLCI Carbon Emission Factors](#2-auslci) | AusLCI | **allowed** | Yes | Source: AusLCI, Australian Life Cycle Assessment Society (www.auslci.com.au) |
| [EPDs published through EPD Australasia](#3-epd-australasia-and-individual-epds) | EPD | **allowed** | Yes | Source: EPD Australasia (epd-australasia.com) |
| [EPD International (International EPD System) library](#4-epd-international-and-other-epd-programmes) | EPD | **allowed** | Yes | Source: The International EPD System (www.environdec.com) |
| [Other EPD programmes with Australian products](#4-epd-international-and-other-epd-programmes) | EPD | **allowed** | Yes | Per programme |
| [Rebuilt verified PCFs](#5-manufacturer-product-carbon-footprints-pcfs) | PCF | **allowed** | Yes | Source: Rebuilt (rebuilt.eco), verified Product Carbon Footprint |
| [Manufacturer product carbon footprints](#5-manufacturer-product-carbon-footprints-pcfs) | PCF | **allowed** | Yes | Per manufacturer, where requested |
| [Generic (custom) factors](#6-generic-custom-factors) | Custom | **allowed** | Yes | Carbon Aggregator, CC BY 4.0 |

## What is recorded for each source

1. Licence or terms, with links and the date reviewed.
2. What the terms say about the **numeric values**.
3. What they say about the **documents**.
4. Attribution requirements.
5. Limits on commercial use.
6. Whether automated or API access is permitted (relevant to ingestion, stage 6).
7. Open questions.

Classifications use the values of `data_source.redistribution`:

| Classification | Meaning | API behaviour |
|---|---|---|
| **allowed** | The registry compiles and serves the source's values. | Values published, with the source's licence summary, attribution and link. |
| **restricted** | A source the registry lists but whose values it does not serve (for example at a publisher's request). | Values withheld; provenance and link shown. |
| **unknown** | Terms not yet established. | Values withheld; provenance and link shown. |

---

## 1. NABERS National Material Emission Factors Database

| | |
|---|---|
| Publisher | NABERS, administered by the NSW Government |
| Data | [National material emission factors database](https://www.nabers.gov.au/publications/national-emission-factors-database), version 2026.3, published 8 October 2026: the database (XLSX, 67 KB) and a technical workbook (XLSX, 4.4 MB). Used by the NABERS Embodied Carbon rating tool, and intended for use where no product EPD is available. |
| Reviewed | 17 December 2026 |
| Terms found | The publication page states no licence. The site's [Terms of use](https://www.nabers.gov.au/terms) cover conduct, privacy and the governing law (New South Wales) and grant no specific licence. The site footer shows "NABERS © Copyright 2026". |
| Database file | Read on 17 December 2026. Its two sheets ("Introduction" and "Emission Factors database") contain no licence or terms statement. The Introduction describes the factors as derived from the EPDs in the NABERS EPD list: a category maximum, minimum and (weighted) average, and a "Default (uncertainty adjusted)" factor, the category maximum multiplied by an uncertainty adjustment. It says the maximum and minimum are not recommended for use. |
| Values | Published for free use by industry. |
| Documents | The registry links to the publication page; it does not host the files. |
| Attribution | Not stated. The registry attributes NABERS and records the database version on each document. |
| Commercial use | Not limited. |
| Automated access | Not addressed. The site refused automated requests during this review; manual download worked. |
| Classification | **allowed** |

The registry uses the **"Default (uncertainty adjusted)"** factors, as the Introduction recommends, not the category maximum or minimum. 46 of them are in the [real dataset](../../real_data/README.md#nabers-nmef-v20263).

## 2. AusLCI

| | |
|---|---|
| Publisher | Australian Life Cycle Assessment Society (ALCAS) |
| Data | The AusLCI database and the "AusLCI Carbon Emission Factors" (V48, including a construction edition, released May 2026), at [auslci.com.au/emission-factors](https://www.auslci.com.au/emission-factors/). The factors can be browsed and searched publicly in an [online table](https://www.auslci.com.au/emission-factors/browse/) (2,012 factors, values shown to 2 decimal places); the full-precision spreadsheets need a free account. |
| Reviewed | 17 December 2026 |
| Terms found | The public [Licence agreement](https://www.auslci.com.au/licence/) page is a disclaimer: no warranty of accuracy, no liability for ALCAS, its members or data suppliers, data is unit-process or cradle-to-gate only, use should follow ISO LCA standards, and claims must not imply ALCAS endorsement. Users accept the terms at registration and before each download. |
| Values | Published for use by industry; the emission factors are shown publicly in the browse table. |
| Documents | The registry links to the browse table and does not host the spreadsheets. |
| Attribution | Not stated. The registry attributes AusLCI and ALCAS and records the release on each document. |
| Commercial use | Not limited on the public page. |
| Automated access | Not addressed. The browse table is public; spreadsheet downloads need an account. |
| Classification | **allowed** |

The registry never implies ALCAS endorsement. 47 construction processes are in the [real dataset](../../real_data/README.md#auslci-v48): 43 from the construction spreadsheet (downloaded 17 December 2026 with a registered account; the file itself carries no licence statement) and 4 from the public browse table.

## 3. EPD Australasia and individual EPDs

| | |
|---|---|
| Publisher | EPD Australasia Ltd (programme operator); each EPD is owned by its manufacturer |
| Data | EPDs registered with EPD Australasia, published at [epd-australasia.com](https://epd-australasia.com) and in the EPD International library |
| Reviewed | 17 December 2026 |
| Terms found | [Terms of Service](https://epd-australasia.com/terms-conditions) (last updated 22 October 2025) and the guideline [Sharing EPDs on EPD owner websites](https://epd-australasia.com/2026/07/guidelines-for-sharing-epds-on-epd-owner-websites/) (10 July 2026) |
| Values | EPDs are public declarations, free to view and download. The terms say intellectual property in an EPD stays with its owner, downloads are for personal or internal business use, and reproducing, distributing or publishing an EPD needs the owner's consent (cl. 3.2). Connecting tools should take note of this for their own use. |
| Documents | The registry links to the official listing and does not host copies, as the sharing guideline asks. |
| Attribution | Information on the website may be cited if EPD Australasia is credited (cl. 2.2.1). |
| Commercial use | Downloads are for personal or internal business use. |
| Automated access | Use of the website with automated scripting tools is prohibited (cl. 2.3.6). The guideline says API access is possible where both EPD Australasia's and EPD International's terms are respected. Ingestion (stage 6) must use a permitted route. |
| Classification | **allowed** |

A first sample of 15 EPDs (16 products) is in the [real dataset](../../real_data/README.md#epd-australasia-first-sample-of-15-epds). The PDFs were downloaded once, at the user's request, one at a time; the registry records their URLs and hashes and does not host them.

## 4. EPD International and other EPD programmes

| | |
|---|---|
| Publisher | EPD International AB (the International EPD System), Stockholm |
| Data | The EPD Library at [environdec.com](https://www.environdec.com), which includes Australasian EPDs; machine-readable ILCD+EPD data through its [Downstream API](https://www.environdec.com/services/api) |
| Reviewed | 17 December 2026 |
| Terms found | [General Terms of Use](https://www.environdec.com/general-terms) (no date shown) |
| Values | The terms say EPD data is owned by the EPD owner and copyright-protected, may be used in applications that follow the terms, and may not be redistributed or sold, nor used to create data products (cl. 3). Connecting tools should take note of this for their own use. |
| Documents | The registry links to the library and does not host copies. |
| Attribution | The International EPD System must be named as the data source (cl. 6). |
| Commercial use | Not separately limited; redistribution and sale are excluded. |
| Automated access | The Downstream API is available to organisations after a formal request and approval. Ingestion (stage 6) through the API needs that approval. |
| Classification | **allowed** |

Other EPD programmes that publish Australian products (for example Global GreenTag, or European programmes for imported products) are treated the same way. Record each programme's terms and attribution here when its first EPD is added.

## 5. Manufacturer product carbon footprints (PCFs)

| | |
|---|---|
| Publisher | Individual manufacturers |
| Terms | Set by each manufacturer, usually a website copyright notice. PCFs are published for customers and designers to use. |
| Attribution | Recorded per manufacturer where requested, in a `data_source` row for that manufacturer (for example `pcf-<manufacturer>`). |
| Classification | **allowed** |

A manufacturer that asks for its values not to be served is reclassified **restricted**.

### Rebuilt

| | |
|---|---|
| Publisher | EcoMarket Data Pty Ltd, trading as Rebuilt; each PCF is owned by its declaration owner (the manufacturer) |
| Data | PCFs prepared in Rebuilt's tool to ISO 14067, verified by Rebuilt (ISO 14064-3, limited assurance) and listed on the public marketplace at [rebuilt.eco/products](https://rebuilt.eco/products), each with a downloadable report |
| Reviewed | 17 December 2026 |
| Terms found | [Terms of Use](https://rebuilt.eco/terms-of-use) (last updated 18 February 2026) |
| Values | The short report of every verified PCF is published on the marketplace (cl. 12). Declaration owners keep ownership of their data (cl. 9). The platform, its databases and content stay Rebuilt's or its licensors', and must not be copied, reproduced, republished or distributed without written permission (cl. 16). Connecting tools should take note of this for their own use. |
| Documents | The registry links to each report and product page and does not host copies. |
| Automated access | No clause on automated access was found. Rebuilt offers an MCP server in early access. Ingestion (stage 6) should use a route Rebuilt provides. |
| Classification | **allowed** |

A first sample of 10 PCFs is in the [real dataset](../../real_data/README.md#rebuilt-pcfs-first-sample-of-10). The reports were downloaded once, at the user's request.

## 6. Generic (custom) factors

Custom factors are the registry's own generic values, used only as a last resort. They are the project's own work (CC BY 4.0), derived from sources in the hierarchy above. Each custom factor records what it is derived from in its source document and notes.

| Possible input | Terms (reviewed 17 December 2026) | Classification |
|---|---|---|
| Sources in §1–5 | As recorded above | As above |
| [National Greenhouse Accounts Factors](https://www.dcceew.gov.au/climate-change/publications/national-greenhouse-accounts-factors), DCCEEW (Commonwealth) | Reported by secondary sources as CC BY 4.0; to be confirmed against the publication's own copyright page. Covers fuels, electricity and some processes, not construction materials. | **allowed**, as an input to custom factors only |

The two custom factors in the illustrative sample are fictional and are not carried into the real dataset.

## 7. Carbon Aggregator's own data and documentation

The registry's own work (its data model, curation, custom factors, documentation and sample data) is licensed under [CC BY 4.0](../../LICENSE-CC-BY-4.0); its code under [MIT](../../LICENSE). These licences never extend to third-party values: each value keeps its publisher's terms, which this register records. Classification: **allowed**, attribution "Carbon Aggregator, CC BY 4.0".

---

## How the classification is enforced

- `data_source.redistribution` holds the classification and `data_source.licence` a short statement of the terms. `data_source.attribution` holds the attribution text ([migration](../../supabase/migrations/20261217000500_enforce_publication_rules.sql)).
- The API (`api_v1`) returns every dataset with its licence summary, attribution and `source_url`.
- Datasets from restricted and unknown sources keep all their provenance, but `gwp_value`, `declared_value`, `normalisation_note` and `source_attributes` are null, `value_withheld` is true and `withheld_reason` explains why.
- The selection engine does not select a withheld value (check `value_withheld`, rule version 1.1), and a designer's choice of one is reported as an incompatible choice.
- Row-level security limits direct table reads by the API roles to datasets from allowed sources.
- Tests: [tests/publication_tests.sql](../../tests/publication_tests.sql).

Reclassifying a source is a one-row change to `data_source` in a migration or the real dataset, recorded here with the date and reason. No code changes.

## Next steps

1. Extend the EPD sample (glass, CLT, insulation, more concrete regions) and decide how to keep EPD values current: EPD International's Downstream API (needs approval) or ECO Platform data services.
2. PCFs: extend beyond masonry as more Rebuilt PCFs are published, and ask Rebuilt about a supported data route (API or MCP).
3. AusLCI: replace the four browse-table processes (clinker, silica fume, poles) with values from the general V48 spreadsheet.
4. Stage 6 ingestion uses only the access routes each publisher permits (§3, §4 and §5): the NABERS download, AusLCI files downloaded by a signed-in maintainer, EPD PDFs supplied locally (no automated access to epd-australasia.com, cl. 2.3.6), and named Rebuilt reports from its published-report host (no crawling of the marketplace). See [docs/ingestion.md](../ingestion.md#sources-and-access-routes).
5. Request Downstream API access from the International EPD System, for structured ILCD+EPD data in place of PDF extraction.

## Change log

| Date | Change |
|---|---|
| 2026-12-17 | First review of all candidate sources. |
| 2026-12-17 | NABERS database file v2026.3 read: no licence statement found. |
| 2026-12-17 | 46 NABERS v2026.3 default factors added to the real dataset. |
| 2026-12-17 | Project position recorded: the registry is an aggregator of process-based LCA data. EPDs (EPD Australasia, EPD International, other programmes), PCFs and NABERS reclassified **allowed**; use of values downstream rests with connecting tools. AusLCI stays unknown. Permission drafts for NABERS, EPD owners and EPD International withdrawn. |
| 2026-12-17 | AusLCI reclassified **allowed** under the project's position; draft request to ALCAS withdrawn. 46 AusLCI V48 processes (138 coefficients) added from the public browse table. |
| 2026-12-17 | AusLCI V48 construction spreadsheet read (no licence statement in the file): 42 processes replaced with full-precision values and recycled aggregate added. |
| 2026-12-17 | 15 EPDs from EPD Australasia added (16 products, 32 coefficients), checked against the PDFs. |
| 2026-12-17 | Rebuilt terms reviewed; `rebuilt` data source added (**allowed**). 10 Rebuilt PCFs added (GWP-fossil), checked against the reports. |
| 2026-12-17 | Stage 6 ingestion framework: one connector per source, using the access routes above. Imports refuse any data source not classified **allowed**. |
