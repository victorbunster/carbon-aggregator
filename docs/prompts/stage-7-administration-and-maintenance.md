# Prompt: Stage 7 (administration and maintenance)

Implementation brief for roadmap stage 7. Agreed on 2026-12-17; not yet implemented. Builds on [stage 6](stage-6-data-ingestion.md) and the API from [stages 3 and 4](stages-3-4-selection-engine-and-api.md).

```text
Stage 7: Administration and maintenance

Using the registry as built in Stages 2-6, add the administration, maintenance and
monitoring needed to keep it reliable as the number of materials, sources and
coefficients grows.

Objective
Let a small team of maintainers review, correct and monitor the registry's data safely,
with a complete history of changes, without a complex user-management system.

Builds on (do not re-implement)
- Stage 6: staging schema, import-run logs, validation, duplicate detection by natural
  keys, batch approval, and superseding of older document versions.
- Stages 3-4: the selection engine and the api_v1 contract.

PART A: Maintainer access
- Use Supabase Auth (e.g. email magic link) for maintainers only. Authorise them through
  a short maintainer list in the database; there is no public sign-up.
- All administrative changes go through database functions that enforce the workflow
  and write an audit log (who, what, when, why). No direct table editing in normal
  operation. The service-role key is never used in a browser.

PART B: Review and correction
- A lightweight admin page (a single static page, like the demo) to: list staged batches
  and records with their validation results; approve or reject records or batches with a
  reason; resolve the material-matching review queue from Stage 6.
- Correcting a published value never overwrites it: the correction is a new coefficient
  that supersedes the old one (linked to it, with a reason), and the old record is kept.
  Withdrawing a record sets its status to withdrawn, with a reason.
- Superseded and withdrawn records remain retrievable by id through the API (clearly
  marked), so earlier calculations can be reproduced. The selection engine continues to
  use active records only.

PART C: History
- A change history for every coefficient and document: created, approved, corrected,
  superseded or withdrawn, with dates, the person responsible and the reason.
- An additive API endpoint for a dataset's history (e.g. GET /datasets/{id}/history).
  Changes to api_v1 must be additive; anything else needs a new API version.

PART D: Source monitoring
- Run the Stage 6 connectors on a schedule (GitHub Actions scheduled workflows, with
  credentials in repository secrets), as dry runs or staging-only imports; nothing is
  published without approval.
- Monitoring views: last successful import per source, failed runs and their errors,
  batches awaiting review, and documents expiring within a set period (e.g. 90 days)
  or already expired but still active.
- Notify maintainers of failures, new or updated source records awaiting review, and
  expiring documents by opening or updating a GitHub issue.

PART E: Data quality
- Quality views or reports that flag: missing or incomplete metadata (URL, validity,
  standard, PCR, source record id); expired documents with active coefficients; values
  far outside the range of other datasets for the same material, unit, indicator and
  modules; and records without registry verification.
- Keep two kinds of verification distinct: the source's own third-party verification
  (already stored) and the registry's check that the record was transcribed and mapped
  correctly (who checked it and when).

PART F: Classification mappings
- Map registry materials to external classification codes (Uniclass, NATSPEC, IFC),
  with the scheme version, and expose them through the API as an additive field.

Requirements
- Australian scope, as before.
- Use existing Supabase features (Auth, row-level security, database functions); no
  separate backend.
- New tables only where needed (maintainer list, audit and change history, mappings).
  Keep the existing API compatible.

Deliverables
1. Migrations for maintainer access, audit and change history, corrections and
   withdrawal, monitoring and quality views, and classification mappings.
2. The admin page.
3. Scheduled import and notification workflows.
4. Tests: permissions (anonymous users and non-maintainers cannot change anything), every
   administrative function, corrections never overwrite, history is complete, monitoring
   and quality views flag the expected records.
5. Documentation: the maintainer workflow (review, approve, correct, withdraw), monitoring
   and alerts, and how to add a maintainer.

Out of scope
- Public user accounts, roles beyond "maintainer", or a full content-management system.
- Redesigning the existing architecture, database model or API.
```
