# Prompt: Stage 5 (licensing and first real data)

Implementation brief for roadmap stage 5. Agreed on 2026-12-17; not yet implemented. Comes after the API ([stages 3 and 4](stages-3-4-selection-engine-and-api.md)) and before ingestion ([stage 6](stage-6-data-ingestion.md)).

```text
Stage 5: Licensing and first real data

Using the existing registry (Stages 2-4), establish the legal basis for using each data
source, enforce it in the public API, and load a small, hand-curated dataset of real
Australian embodied carbon coefficients.

Objective
Move the registry from illustrative sample data to real, verified data, publishing only
what each source's terms allow, and record those terms so that Stage 6 (automated
ingestion) only implements cleared sources.

PART A: Source licence review
- Review the published terms of each candidate source: NABERS National Material Emission
  Factors, AusLCI, EPD Australasia and individual EPDs, international EPD databases with
  Australian products, manufacturer PCFs, and the material behind the custom fallback
  factors.
- For each source, record: licence or terms (with links and the date reviewed); whether
  numeric values may be reproduced and redistributed; whether documents may be stored or
  redistributed; attribution requirements; commercial-use limits; whether automated or
  API access is permitted; and open questions.
- Classify each source as allowed, restricted or unknown, matching
  data_source.redistribution, and set data_source.licence accordingly.
- Where permission is needed, draft a request to the publisher (draft only; the project
  owner sends it).
- This is a documented review, not legal advice. Flag anything that needs legal sign-off.

PART B: Publication rules in the database and API
- The public API publishes values only from sources classified as allowed.
- For restricted or unknown sources, keep the record and show its provenance, but
  withhold the value: gwp_value and declared values are null and a value_withheld flag
  explains why. The selection engine must not select a withheld value.
- Where a licence requires attribution, include the attribution text in API responses.
- Enforce this in the database (api_v1 views and functions, row-level security), not
  only in documentation. Make schema changes by new migrations; add columns only if the
  existing fields cannot hold what is needed.

PART C: First curated real dataset
- Select a small, representative set (about 20-50 coefficients) for common Australian
  construction materials: concrete grades, reinforcing and structural steel, aluminium,
  glass, plasterboard, timber, insulation, masonry and asphalt. Use only sources cleared
  as allowed in Part A, and cover several source types where possible.
- Extend the material list and categories as needed, and document the mapping decisions.
- Transcribe each value exactly as published, with the document identifier, version,
  publication and validity dates, URL, retrieval date and a precise source record id
  (table, row or page). Compute normalised values with the existing rule.
- Check every record against its source document a second time, and record who checked
  it and when.
- Store the dataset in the same JSON structure as sample_data/sample_registry.json, in a
  separate file clearly marked as real data, validated by the same checks. Never mix
  fictional sample records into it.

PART D: Environments
- The sample seed stays for local development, CI and the demo.
- Document how a hosted production project is built: the migrations plus the real
  dataset, never the sample seed.

Deliverables
1. docs/licensing/source-register.md: the per-source review (Part A).
2. Draft permission requests where needed.
3. Migrations implementing the publication rules (Part B), with tests showing withheld
   values, attribution and that the selection engine skips withheld data.
4. The curated real dataset, its import process, and the verification record (Part C).
5. Production setup instructions (Part D).
6. Updated READMEs, docs/data-model.md and the licence section: the project's CC BY 4.0
   covers its own data and documentation; third-party values keep their own terms.

Out of scope
- Automated ingestion, connectors, PDF extraction and scraping (Stage 6).
- Sending permission requests or giving legal advice.
- Any data from sources not cleared as allowed.
```
