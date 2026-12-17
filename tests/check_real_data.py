"""Checks on the real dataset (real_data/registry.json). No database needed.

Runs the same integrity checks as the sample data (tests/registry_checks.py),
plus the rules for real data:

  * the file is marked as real data and contains nothing from the sample;
  * every value comes from a source classified 'allowed';
  * every source has its licence recorded;
  * documents have a URL and retrieval date, and ids are UUIDs;
  * every coefficient has a complete verification record: transcribed and
    then checked a second time against the source, with who and when;
  * supabase/real_data.sql embeds the JSON unchanged.

    python tests/check_real_data.py
"""
import json
import re
import sys
from datetime import date
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from registry_checks import check_registry  # noqa: E402

root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1]
raw_json = (root / "real_data" / "registry.json").read_text(encoding="utf-8")
reg = json.loads(raw_json)
real_sql = (root / "supabase" / "real_data.sql").read_text(encoding="utf-8")
sample = json.loads((root / "sample_data" / "sample_registry.json").read_text(encoding="utf-8"))

errors = check_registry(reg, root)


def need(cond, msg):
    if not cond:
        errors.append(msg)


UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")


def is_date(s):
    try:
        date.fromisoformat(s)
        return True
    except (TypeError, ValueError):
        return False


# Marked as real data, nothing from the sample
need(reg.get("_notice", "").startswith("REAL DATA"), "real dataset must be marked REAL DATA in _notice")
need("$json$\n" + raw_json + "$json$" in real_sql,
     "supabase/real_data.sql does not embed real_data/registry.json unchanged: run python scripts/build_real_data_sql.py")
text = json.dumps({k: v for k, v in reg.items() if not k.startswith("_")}).lower()  # records, not the notices
for marker in ("example.org", "illustrative sample", "fictional", "example readymix", "example steel"):
    need(marker not in text, f"sample marker found in real data: {marker!r}")
for t in ("manufacturer", "product", "source_document", "carbon_coefficient"):
    clash = {r["id"] for r in reg[t]} & {r["id"] for r in sample[t]}
    need(not clash, f"{t} ids also used in the sample data: {sorted(clash)}")

# Sources: licence recorded; values only from allowed sources
srcs = {s["id"]: s for s in reg["data_source"]}
for s in reg["data_source"]:
    need(bool((s.get("licence") or "").strip()), f"data_source {s['id']}: licence must be recorded")
    need(s.get("attribution") is None or s["attribution"].strip(), f"data_source {s['id']}: blank attribution")
doc_src = {d["id"]: d["data_source_id"] for d in reg["source_document"]}
for d in reg["source_document"]:
    need(bool(UUID.match(d["id"])), f"source_document {d['id']}: id must be a UUID")
    need(bool(d.get("url")), f"source_document {d['id']}: url is required")
    need(bool(d.get("retrieved_at")), f"source_document {d['id']}: retrieved_at is required")
for c in reg["carbon_coefficient"]:
    need(bool(UUID.match(c["id"])), f"carbon_coefficient {c['id']}: id must be a UUID")
    s = srcs.get(doc_src.get(c["source_document_id"]), {})
    need(s.get("redistribution") == "allowed",
         f"{c['id']}: source {s.get('id')} is {s.get('redistribution')!r}; only 'allowed' sources may supply values")

# Verification record: one complete entry per coefficient
ver = reg.get("verification")
need(isinstance(ver, list), "missing verification list")
ver = ver or []
by_coef = {}
for v in ver:
    by_coef.setdefault(v.get("coefficient_id"), []).append(v)
coef_ids = {c["id"] for c in reg["carbon_coefficient"]}
for cid in coef_ids:
    entries = by_coef.get(cid, [])
    need(len(entries) == 1, f"{cid}: needs exactly one verification entry, found {len(entries)}")
    for v in entries:
        for f in ("transcribed_by", "checked_by", "checked_against"):
            need(bool((v.get(f) or "").strip()), f"{cid}: verification.{f} is required")
        need(is_date(v.get("transcribed_on")) and is_date(v.get("checked_on")),
             f"{cid}: verification dates must be YYYY-MM-DD")
        if is_date(v.get("transcribed_on")) and is_date(v.get("checked_on")):
            need(v["checked_on"] >= v["transcribed_on"], f"{cid}: checked before it was transcribed")
        need(v.get("result") == "match", f"{cid}: verification result must be 'match' (fix the record and check again)")
for cid in by_coef:
    need(cid in coef_ids, f"verification entry for unknown coefficient {cid}")

print("real dataset:", ", ".join(f"{t} {len(reg[t])}" for t in
                                 ("data_source", "source_document", "material", "carbon_coefficient")))
print("errors:" if errors else "all checks passed", *errors, sep="\n  ")
sys.exit(1 if errors else 0)
