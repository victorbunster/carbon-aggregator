"""Integrity checks shared by the sample and the real dataset. No database needed.

check_registry(reg, root) mirrors the schema's constraints (foreign keys,
units, normalisation, validity, natural keys) for a dataset in the JSON
structure of sample_data/sample_registry.json, using the reference data in
supabase/migrations/*_insert_reference_data.sql. Returns a list of errors.
"""
import re
from decimal import Decimal as D
from pathlib import Path

TABLES = ("material_category", "material", "manufacturer", "product", "data_source", "source_document",
          "carbon_coefficient")


def reference_codes(root):
    """Codes of source_type, geography, lifecycle_module and gwp_indicator."""
    ref_files = sorted((Path(root) / "supabase" / "migrations").glob("*_insert_reference_data.sql"))
    assert len(ref_files) == 1, f"expected one reference-data migration, found {ref_files}"
    ref_sql = ref_files[0].read_text(encoding="utf-8")

    def ref_codes(table):
        block = re.search(rf"INSERT INTO {table} \(.*?\) VALUES\n(.*?);\n", ref_sql, re.S).group(1)
        return {re.match(r"\s*\('([^']*)'", line).group(1) for line in block.splitlines()}

    return tuple(ref_codes(t) for t in ("source_type", "geography", "lifecycle_module", "gwp_indicator"))


def check_registry(reg, root):
    errors = []

    def need(cond, msg):
        if not cond:
            errors.append(msg)

    for t in TABLES:
        need(isinstance(reg.get(t), list), f"missing table {t}")
    if errors:
        return errors
    src_types, geos, mods, inds = reference_codes(root)
    ids = lambda t: {r["id"] for r in reg[t]}
    cats, mats, mfrs, prods, srcs, docs = (ids(t) for t in
                                           ("material_category", "material", "manufacturer", "product", "data_source", "source_document"))
    for t in ("material_category", "material", "manufacturer", "product", "data_source", "source_document", "carbon_coefficient"):
        need(len(ids(t)) == len(reg[t]), f"duplicate id in {t}")

    for c in reg["material_category"]:
        need(c["parent_id"] in cats | {None}, f"category parent {c}")
    mat_unit = {m["id"]: m["functional_unit"] for m in reg["material"]}
    names = [m["name"].lower() for m in reg["material"]]
    need(len(names) == len(set(names)), "duplicate material name (case-insensitive)")
    for m in reg["material"]:
        need(m["category_id"] in cats, f"material category {m['id']}")
        need(m["functional_unit"] in {"kg", "m3", "m2"}, f"material unit {m['id']}")
    prod_mat = {}
    for p in reg["product"]:
        need(p["material_id"] in mats and p["manufacturer_id"] in mfrs, f"product fk {p['id']}")
        prod_mat[p["id"]] = p["material_id"]
    for s in reg["data_source"]:
        need(s["source_type"] in src_types, f"source type {s['id']}")
        need(s["redistribution"] in {"allowed", "restricted", "unknown"}, f"redistribution {s['id']}")
    keys = set()
    for d in reg["source_document"]:
        need(d["data_source_id"] in srcs, f"doc source {d['id']}")
        need(d["version"], f"doc version {d['id']}")
        need(d["valid_until"] is None or d["valid_until"] >= d["valid_from"], f"doc validity {d['id']}")
        k = (d["data_source_id"], d["external_id"], d["version"])
        need(k not in keys, f"doc natural key {k}")
        keys.add(k)

    record_keys = set()
    for c in reg["carbon_coefficient"]:
        i = c["id"]
        need(c["material_id"] in mats, f"{i} material")
        need(bool(c["source_record_id"]), f"{i} source_record_id is required")
        rk = (c["source_document_id"], c["source_record_id"], c["gwp_indicator"])
        need(rk not in record_keys, f"{i} duplicate source record {rk}")
        record_keys.add(rk)
        need(c["source_document_id"] in docs, f"{i} document")
        need(c["geography_code"] in geos, f"{i} geography")
        need(c["gwp_indicator"] in inds, f"{i} indicator")
        need(c["unit"] == mat_unit[c["material_id"]], f"{i} unit != material functional unit")
        if c["product_id"]:
            need(prod_mat.get(c["product_id"]) == c["material_id"], f"{i} product/material mismatch")
        need(set(c["modules"]) <= mods and c["modules"], f"{i} modules")
        mult = 1000 if c["declared_value_unit"] == "tCO2e" else 1
        calc = D(str(c["declared_value"])) * mult / D(str(c["declared_quantity"])) * D(str(c["normalisation_factor"]))
        gwp = D(str(c["gwp_value"]))
        need(abs(gwp - calc) <= D("1e-6") * max(abs(gwp), 1), f"{i} normalisation {gwp} vs {calc}")
    return errors
