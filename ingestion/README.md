# ingestion

The registry's import framework (roadmap stage 6). It uses only the Python standard library (3.12 or later); the database is reached through `psql`, and PDF text through `pdftotext`.

```
python -m ingestion run <source> [options] [--dry-run]   stage a run (nothing is published)
python -m ingestion show <run>                           review it
python -m ingestion approve <run> --by "<name>"          publish it in one transaction
python -m ingestion monitor                              what needs attention (failed imports, reviews, expiring documents)
```

Sources: `nabers`, `auslci`, `epd-australasia`, `rebuilt-pcf` and `custom`. Set `DATABASE_URL` (or the `PG*` variables) first.

The full guide is [docs/ingestion.md](../docs/ingestion.md). It covers access routes, review, versions, mapping files and adding a connector.

```
ingestion/
├── cli.py              command line
├── pipeline.py         fetch → detect changes → extract → map → validate → stage
├── retrieve.py         downloads (client identified, robots.txt, rate limit) and local files
├── sources.py          spreadsheet and PDF text readers
├── records.py          staged records, normalisation rule, UUIDv7 ids
├── validate.py         validation before staging
├── db.py               psql wrapper
├── monitor.py          the monitoring report (Markdown or JSON)
├── connectors/         one module per source
├── mappings/           source names → registry materials (no materials are created)
└── custom/             maintainer-curated coefficients for the custom connector
```
