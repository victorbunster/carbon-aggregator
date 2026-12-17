"""Static integrity checks on the sample data. No database needed.

Mirrors the schema's constraints (foreign keys, units, normalisation, validity)
against sample_data/sample_registry.json and the reference-data migration in
supabase/migrations/ (see tests/registry_checks.py). Also checks that
supabase/seed.sql embeds the JSON unchanged.

    python tests/check_sample_data.py
"""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from registry_checks import check_registry  # noqa: E402

root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1]
raw_json = (root / "sample_data" / "sample_registry.json").read_text(encoding="utf-8")
reg = json.loads(raw_json)
seed_sql = (root / "supabase" / "seed.sql").read_text(encoding="utf-8")

errors = check_registry(reg, root)


def need(cond, msg):
    if not cond:
        errors.append(msg)


need("$json$\n" + raw_json + "$json$" in seed_sql, "supabase/seed.sql does not embed sample_registry.json unchanged")
need(reg.get("_notice", "").startswith("ILLUSTRATIVE SAMPLE"), "sample dataset must be marked ILLUSTRATIVE SAMPLE")

n = len(reg["carbon_coefficient"])
need(n == 24, f"expected 24 coefficients, got {n}")
by_type = {}
doc_src = {d["id"]: d["data_source_id"] for d in reg["source_document"]}
src_type = {s["id"]: s["source_type"] for s in reg["data_source"]}
for c in reg["carbon_coefficient"]:
    t = src_type[doc_src[c["source_document_id"]]]
    by_type[t] = by_type.get(t, 0) + 1
print("coefficients by source type:", by_type)
print("errors:" if errors else "all checks passed", *errors, sep="\n  ")
sys.exit(1 if errors else 0)
