"""The monitoring report: what needs a maintainer's attention.

    python -m ingestion monitor [--days 90]          Markdown (the GitHub issue body)
    python -m ingestion --json monitor [--days 90]   the report as JSON

The report comes from admin.monitoring_report(): last successful import per
source, failed imports not yet followed by a successful run, imports awaiting
review, documents expired or expiring within the window that still have active
datasets, and the number of data-quality issues per check.
"""
from . import db

ADMIN_PAGE = "admin/index.html"
DOCS = "docs/administration.md"


def report(days=90):
    return db.query(f"SELECT admin.monitoring_report({int(days)})")


def alerts(rep):
    """The number of items that need action (quality issues are reported, not alerted)."""
    return len(rep["failed_runs"]) + len(rep["pending_reviews"]) + len(rep["documents_expiring"])


def _cell(value):
    return str("—" if value in (None, "") else value).replace("|", "\\|").replace("\n", " ")


def _table(headers, rows):
    lines = ["| " + " | ".join(headers) + " |", "|" + "---|" * len(headers)]
    lines += ["| " + " | ".join(_cell(v) for v in row) + " |" for row in rows]
    return "\n".join(lines)


def _when(ts):
    return ts[:16].replace("T", " ") if ts else None


def markdown(rep):
    failed, pending, expiring = rep["failed_runs"], rep["pending_reviews"], rep["documents_expiring"]
    expired = [d for d in expiring if d["state"] == "expired"]
    n = alerts(rep)
    out = [f"## Registry monitoring report, {rep['generated_at'][:10]}", ""]
    if n:
        out.append(f"**{n} item{'s' if n != 1 else ''} need{'' if n != 1 else 's'} attention**: "
                   f"{len(failed)} failed import{'s' if len(failed) != 1 else ''}, "
                   f"{len(pending)} import{'s' if len(pending) != 1 else ''} awaiting review, "
                   f"{len(expired)} expired document{'s' if len(expired) != 1 else ''} still in use, "
                   f"{len(expiring) - len(expired)} expiring within {rep['expiry_window_days']} days.")
    else:
        out.append("Nothing needs attention.")
    out.append("")
    if failed:
        out += ["### Failed imports", "",
                _table(["Run", "Source", "When", "Error"],
                       [(f"#{r['run_id']}", r["data_source_id"], _when(r["started_at"]), r["error"]) for r in failed]),
                "", "Fix the cause, then run the import again; a later successful run of the same source clears the failure.", ""]
    if pending:
        out += ["### Imports awaiting review", "",
                _table(["Run", "Source", "Staged", "New", "Changed", "Unmatched", "Values to check"],
                       [(f"#{r['run_id']}", r["data_source_id"], _when(r["started_at"]), r["counts"].get("new"),
                         r["counts"].get("changed"), r["unmatched"], r["counts"].get("requires_review")) for r in pending]),
                "", "Review and approve or reject them in the maintainer console or with `python -m ingestion show <run>`.", ""]
    if expiring:
        out += [f"### Documents expired or expiring within {rep['expiry_window_days']} days", "",
                _table(["Document", "Source", "Valid until", "State", "Days", "Active datasets"],
                       [(f"{d['external_id']} {d['version']}", d["data_source_id"], d["valid_until"], d["state"],
                         d["days_left"], d["active_datasets"]) for d in expiring]),
                "", "Look for a new version from the publisher; if none is coming, withdraw the document's datasets.", ""]
    out += ["### Imports by source", "",
            _table(["Source", "Active datasets", "Last successful import", "Last approved", "Last failure"],
                   [(s["data_source_id"], s["active_datasets"], _when(s["last_successful_run_at"]),
                     _when(s["last_approved_at"]), _when(s["last_failed_at"])) for s in rep["import_status"]]), ""]
    quality = rep.get("quality_counts") or {}
    out += ["### Data quality", "",
            (_table(["Check", "Issues"], sorted(quality.items())) if quality else "No issues."), "",
            f"Details in the maintainer console ({ADMIN_PAGE}) and in `{DOCS}`."]
    return "\n".join(out) + "\n"
