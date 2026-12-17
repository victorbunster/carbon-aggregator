"""Carbon Aggregator ingestion framework (roadmap stage 6).

Connectors collect embodied carbon data from the sources cleared in the
licence review (docs/licensing/source-register.md), map it to the registry's
data model, validate it and stage it in the private `ingestion` schema.
Nothing reaches the published tables until a maintainer approves a run.

    python -m ingestion run <source> [options] [--dry-run]
    python -m ingestion show <run id>
    python -m ingestion approve <run id> --by "<name>"

See ingestion/README.md.
"""

VERSION = "0.1.0"
