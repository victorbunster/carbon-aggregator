"""The shared pipeline: fetch -> detect changes -> extract -> map -> validate -> stage."""
import logging
import traceback

from . import db
from .records import Ignored, Record
from .validate import validate

log = logging.getLogger("ingestion")


def known_files(data_source_id):
    rows = db.query(f"SELECT coalesce(jsonb_agg(sha256), '[]') FROM ingestion.known_files({db.text(data_source_id)})")
    return set(rows or [])


def build_batch(connector, args, reference, known=frozenset(), force=False):
    """Retrieve and extract everything; return the batch to stage. Errors in one
    record or one file are recorded against it and never stop the run."""
    items = connector.retrieve(args)
    files, records, ignored = [], [], 0
    for i, item in enumerate(items):
        key = f"f{i + 1}"
        unchanged = item.sha256 in known and not force
        files.append(item.as_file(key, unchanged))
        if unchanged:
            log.info("%s: unchanged since it was published, skipped", item.location)
            continue
        try:
            for rec in connector.extract(item, args, reference):
                if isinstance(rec, Ignored):
                    ignored += 1
                    continue
                rec.file_key = key
                try:
                    validate(rec, reference)
                except Exception as err:  # a validation bug must not stop the run
                    rec.errors.append(f"validation failed: {err}")
                records.append(rec)
        except Exception as err:
            log.error("%s: extraction failed: %s", item.location, err)
            log.debug(traceback.format_exc())
            records.append(Record.failed(key, item.location, err))
    # the natural key must be unique within a run
    seen = set()
    for rec in records:
        if not rec.errors:
            if rec.key() in seen:
                rec.errors.append("duplicate of another record in this run (same document, version, record id and indicator)")
            seen.add(rec.key())
    return {"data_source_id": connector.data_source_id, "connector": connector.name,
            "connector_version": connector.version, "options": connector.options(args), "ignored": ignored,
            "files": files, "records": [r.to_json() for r in records]}


def run(connector, args, dry_run=False, force=False):
    from .validate import reference_data
    reference = reference_data()
    try:
        batch = build_batch(connector, args, reference, set() if force else known_files(connector.data_source_id), force)
    except Exception as err:
        if not dry_run:
            db.query(f"SELECT to_jsonb(ingestion.record_failure({db.text(connector.data_source_id)}, {db.text(connector.name)}, "
                     f"{db.text(connector.version)}, {db.jsonb(connector.options(args))}, {db.text(str(err))}))")
        raise
    return db.query(f"SELECT ingestion.stage({db.jsonb(batch)})", rollback=dry_run)
