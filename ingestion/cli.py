"""Command line: python -m ingestion <command> ...

    run <source> [options] [--dry-run] [--force]   fetch, extract, validate and stage a run
    runs [--source S]                              list recent runs
    show <run>                                     a run's records, changes and errors
    queue                                          records waiting for a material match
    match <record> <material> --by NAME            resolve a queued record
    approve <run> --by NAME [--note T] [--reviewed]   publish a staged run (one transaction)
    reject <run> --by NAME [--note T]              close a run without publishing
    exclude <record> --by NAME --reason T          leave a staged record out of its run
    monitor [--days N] [--fail-on-alert]           the monitoring report (Markdown, or --json)

The database connection comes from DATABASE_URL or the PG* variables.
"""
import argparse
import json
import logging
import sys

from . import VERSION, db, monitor, pipeline
from .connectors import CONNECTORS


def _print_summary(summary, verbose=False):
    run = summary["run"]
    counts = run.get("counts") or {}
    print(f"run {run['id']}  {run['data_source_id']} ({run['connector']} {run['connector_version']})  {run['outcome']}")
    if run.get("reviewed_by"):
        print(f"  reviewed by {run['reviewed_by']} at {run['reviewed_at']}" + (f": {run['review_note']}" if run.get("review_note") else ""))
    if run.get("error"):
        print(f"  error: {run['error']}")
    order = ["files", "files_unchanged", "records", "new", "changed", "unchanged", "unmatched", "rejected", "excluded",
             "retired", "ignored", "requires_review", "published", "corrected", "superseded", "documents_added"]
    print("  " + ", ".join(f"{k.replace('_', ' ')} {counts[k]}" for k in order if k in counts))
    for r in summary["records"]:
        if r["change"] == "unchanged" and not verbose:
            continue
        flag = " [review values]" if r["requires_review"] and r["change"] in ("new", "changed") else ""
        print(f"  #{r['id']} {r['change']:<9} {r['key']}  -> {r['material_id'] or '(no material)'}  {r['value']}{flag}")
        if r["name"]:
            print(f"       {r['name']}  [{r['extraction_method']}]")
        for e in r["errors"] or []:
            print(f"       error: {e}")
        if r.get("excluded_reason"):
            print(f"       excluded: {r['excluded_reason']}")
        for field, v in (r["changed_fields"] or {}).items():
            print(f"       {field}: {v['published']} -> {v['staged']}")


def main(argv=None):
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    parser = argparse.ArgumentParser(prog="python -m ingestion", description="Carbon Aggregator ingestion framework")
    parser.add_argument("--version", action="version", version=VERSION)
    parser.add_argument("-v", "--verbose", action="store_true")
    parser.add_argument("--json", action="store_true", help="print results as JSON")
    sub = parser.add_subparsers(dest="command", required=True)

    run = sub.add_parser("run", help="run a connector and stage its records")
    run_sub = run.add_subparsers(dest="source", required=True)
    for name, cls in CONNECTORS.items():
        p = run_sub.add_parser(name, help=cls.description)
        cls().add_arguments(p)
        p.add_argument("--dry-run", action="store_true", help="validate and classify, then roll back")
        p.add_argument("--force", action="store_true", help="extract files even if they were already published")

    runs = sub.add_parser("runs", help="list recent runs")
    runs.add_argument("--source")
    runs.add_argument("--limit", type=int, default=20)
    show = sub.add_parser("show", help="show a run")
    show.add_argument("run", type=int)
    show.add_argument("--all", action="store_true", help="include unchanged records")
    sub.add_parser("queue", help="records waiting for a material match")
    match = sub.add_parser("match", help="assign a material to a queued record")
    match.add_argument("record", type=int)
    match.add_argument("material")
    match.add_argument("--by", required=True)
    approve = sub.add_parser("approve", help="publish a staged run")
    approve.add_argument("run", type=int)
    approve.add_argument("--by", required=True, help="who approves (recorded)")
    approve.add_argument("--note")
    approve.add_argument("--reviewed", action="store_true",
                         help="confirm that values extracted from PDFs were checked against their sources")
    reject = sub.add_parser("reject", help="close a run without publishing")
    reject.add_argument("run", type=int)
    reject.add_argument("--by", required=True)
    reject.add_argument("--note")
    exclude = sub.add_parser("exclude", help="leave a staged record out of its run, with a reason")
    exclude.add_argument("record", type=int)
    exclude.add_argument("--by", required=True)
    exclude.add_argument("--reason", required=True)
    mon = sub.add_parser("monitor", help="the monitoring report: failed imports, reviews, expiring documents, quality")
    mon.add_argument("--days", type=int, default=90, help="expiry window in days (default 90)")
    mon.add_argument("--fail-on-alert", action="store_true", help="exit with status 3 when something needs attention")

    args = parser.parse_args(argv)
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO, format="%(levelname)s %(message)s")
    try:
        if args.command == "run":
            result = pipeline.run(CONNECTORS[args.source](), args, dry_run=args.dry_run, force=args.force)
            if args.dry_run:
                print("dry run: nothing was staged")
        elif args.command == "runs":
            where = f"WHERE data_source_id = {db.text(args.source)}" if args.source else ""
            result = db.query(f"""SELECT coalesce(jsonb_agg(r ORDER BY id DESC), '[]') FROM (
                SELECT id, data_source_id, connector, outcome, started_at, counts, reviewed_by
                FROM ingestion.import_run {where} ORDER BY id DESC LIMIT {int(args.limit)}) r""")
            if not args.json:
                for r in result:
                    c = r["counts"] or {}
                    print(f"{r['id']:>5}  {r['started_at'][:19]}  {r['data_source_id']:<18} {r['outcome']:<10} "
                          f"new {c.get('new', 0)}, changed {c.get('changed', 0)}, unmatched {c.get('unmatched', 0)}, "
                          f"rejected {c.get('rejected', 0)}" + (f"  ({r['reviewed_by']})" if r["reviewed_by"] else ""))
                return 0
        elif args.command == "show":
            result = db.query(f"SELECT ingestion.summary({args.run})")
            if result is None:
                print(f"run {args.run} not found")
                return 1
            if not args.json:
                _print_summary(result, verbose=args.all)
                return 0
        elif args.command == "queue":
            result = db.query("""SELECT coalesce(jsonb_agg(jsonb_build_object('record', s.id, 'run', s.run_id,
                    'source', r.data_source_id, 'name', s.record_name, 'key', s.source_record_id,
                    'unit', s.coefficient ->> 'unit') ORDER BY s.id), '[]')
                FROM ingestion.staged_record s JOIN ingestion.import_run r ON r.id = s.run_id
                WHERE s.change = 'unmatched' AND r.outcome IN ('staged', 'no_changes')""")
            if not args.json:
                for q in result:
                    print(f"#{q['record']} (run {q['run']}, {q['source']}) {q['name']}  per {q['unit']}  [{q['key']}]")
                print(f"{len(result)} records waiting for a material: python -m ingestion match <record> <material> --by NAME")
                return 0
        elif args.command == "match":
            result = db.query(f"SELECT ingestion.set_material({args.record}, {db.text(args.material)}, {db.text(args.by)})")
        elif args.command == "approve":
            result = db.query(f"SELECT ingestion.approve({args.run}, {db.text(args.by)}, {db.text(args.note)}, {str(args.reviewed).lower()})")
        elif args.command == "reject":
            result = db.query(f"SELECT ingestion.reject({args.run}, {db.text(args.by)}, {db.text(args.note)})")
        elif args.command == "exclude":
            result = db.query(f"SELECT ingestion.exclude_record({args.record}, {db.text(args.by)}, {db.text(args.reason)})")
        elif args.command == "monitor":
            result = monitor.report(args.days)
            if args.json:
                print(json.dumps(result, indent=2, ensure_ascii=False))
            else:
                print(monitor.markdown(result), end="")
            return 3 if args.fail_on_alert and monitor.alerts(result) else 0
    except (db.DatabaseError, ValueError, FileNotFoundError, PermissionError, OSError) as err:
        print(f"error: {err}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(result, indent=2, ensure_ascii=False))
    elif result is not None:
        _print_summary(result)
    return 0
