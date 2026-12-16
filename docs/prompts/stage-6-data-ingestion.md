# Prompt: Stage 6 (data ingestion)

Implementation brief for roadmap stage 6. Agreed on 2026-12-17; not yet implemented. Depends on the licence review in [stage 5](stage-5-licensing-and-first-real-data.md).

```text
Stage 6: Data ingestion

Using the existing registry database (Stages 2-4) and the licence review from Stage 5,
develop a modular Python ingestion framework that collects embodied carbon data from
Australian sources, stages it for review, and publishes approved records.

Objective
Automate the collection, extraction, harmonisation and import of embodied carbon
coefficients, so the registry stays current without manual data entry while every
published record remains traceable and reviewed.

Sources (implement only those cleared in the Stage 5 licence review)
1. NABERS National Material Emission Factors.
2. AusLCI.
3. EPDs: Australian EPD programme operators (EPD Australasia first), and international
   EPD databases that hold EPDs for products sold in Australia.
4. Manufacturer PCFs, where published in a usable form.
5. Custom fallback factors: the registry's own curated set, maintained as a file in the
   repository and imported through the same framework.
ecoinvent is not a source.

Architecture
- A Python package (ingestion/) with one connector per source, all sharing a common
  pipeline: fetch -> detect changes -> extract -> map -> validate -> stage.
- Use official APIs or official downloadable datasets. Build a scraper only where no
  official access exists, the terms permit it, and the Stage 5 review approved it.
  Respect robots.txt and rate limits, and identify the client.
- A command-line entry point, e.g. `python -m ingestion run <source> [--dry-run]`.
- Configuration and credentials from environment variables, never in the repository.

Staging and publication
- New migrations add a private staging schema, not exposed through the API, recording:
  each import run (source, time, connector version, outcome, counts); each retrieved file
  or response (URL, retrieval time, content hash); and each extracted record with its
  validation results and review status.
- Connectors write only to staging. Records reach the published tables only through an
  approval step: a maintainer reviews a batch summary (new, changed, unchanged and
  rejected records) and approves it with a command that publishes it in one transaction
  and records who approved it and when. No user interface yet.
- Do not store raw source files in the repository or publish them; keep the URL, source
  identifier and content hash. Do not assume documents may be redistributed.

Mapping and validation
- Map source fields to the existing data model: data_source, source_document,
  carbon_coefficient and its modules, product and manufacturer. Keep the declared value
  and units exactly as published, compute the normalised value with the existing rule,
  and keep other source fields in source_attributes.
- Match each record to an existing material. Records that cannot be matched with
  confidence go to a review queue; never create materials automatically.
- Validate units, GWP indicator (label it, never convert between GWP variants),
  life-cycle modules, geography, validity dates and required provenance before staging.
  The database constraints check them again on publication.

Repeatable imports and updates
- Importing the same source again creates no duplicates. Use the database's natural keys:
  (data source, document identifier, version) for documents, and (document, source
  record id, indicator) for coefficients.
- Skip unchanged records. A new version of a document is a new document; when it is
  published, mark the previous version's coefficients as superseded, never delete them.
- A failed run leaves the published data untouched and can be rerun safely.

EPDs
- Prefer structured data (APIs, machine-readable formats such as ILCD+EPD) over PDFs.
- Where only PDFs exist, extract automatically; manual upload must not be the normal
  workflow. Record the extraction method for every value, and always require review of
  PDF-extracted records before publication.
- Preserve the original document URL and registration number.

Requirements
- Log every run, with clear errors per record; one bad record must not stop an import.
- Tests run offline in CI on small fixture files (synthetic or permitted extracts), never
  against live sources.
- Minimal, pinned dependencies.

Deliverables
1. Ingestion framework, staging migrations and the approval command.
2. NABERS importer.
3. AusLCI importer.
4. EPD connector prototype (EPD Australasia first).
5. Example PCF importer.
6. Custom fallback importer.
7. Tests for the framework and each connector, including re-importing without duplicates
   and handling a new document version.
8. Documentation: running imports, reviewing and approving batches, and adding a new
   connector.

Out of scope
- Scheduled runs, source monitoring and expiry alerts (Stage 7).
- A review user interface or authentication.
- Any source whose terms have not been cleared; bypassing authentication, paywalls or
  licence restrictions; general-purpose web crawling.
```
