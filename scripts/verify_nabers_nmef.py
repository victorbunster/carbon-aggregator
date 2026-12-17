"""Check the NABERS records in real_data/registry.json against the NABERS file.

    python scripts/verify_nabers_nmef.py "<path to National material emission factors database - v2026.3.xlsx>"

Download the file from the NABERS publication page (the URL is in the source
document record). The script refuses a file whose SHA-256 differs from the one
recorded. It reads each cited cell of the sheet "Emission Factors database"
and compares it with every transcribed field: the NABERS names, declared
value and unit, normalised value, data quality rating, uncertainty
adjustment, per-kg value, biogenic storage, conversion, weighted-average flag
and note. It also checks the version and publication date on the
Introduction sheet. It writes nothing. Exit code 0 means every field matches.

Standard library only, so it can be run anywhere.
"""
import hashlib
import json
import re
import sys
import zipfile
from datetime import date, timedelta
from pathlib import Path
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
NS = "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}"
REL = "{http://schemas.openxmlformats.org/officeDocument/2006/relationships}id"
UNITS = {"m³": ("m3", "m3", 1), "m²": ("m2", "m2", 1), "kg": ("kg", "kg", 1), "tonne": ("t", "kg", 0.001)}


def read_sheets(path):
    """{sheet name: {cell ref: value as text}} from an .xlsx file."""
    z = zipfile.ZipFile(path)
    shared = ["".join(t.text or "" for t in si.iter(NS + "t"))
              for si in ET.fromstring(z.read("xl/sharedStrings.xml")).findall(NS + "si")]
    rels = {r.get("Id"): r.get("Target") for r in ET.fromstring(z.read("xl/_rels/workbook.xml.rels"))}
    out = {}
    for sheet in ET.fromstring(z.read("xl/workbook.xml")).find(NS + "sheets"):
        target = rels[sheet.get(REL)].lstrip("/")
        target = target if target.startswith("xl/") else "xl/" + target
        cells = {}
        for c in ET.fromstring(z.read(target)).iter(NS + "c"):
            v = c.find(NS + "v")
            if v is not None:
                cells[c.get("r")] = shared[int(v.text)] if c.get("t") == "s" else v.text
        out[sheet.get("name")] = cells
    return out


def same_number(a, b):
    return abs(float(a) - float(b)) <= 1e-9 * max(abs(float(a)), abs(float(b)), 1)


def main(xlsx):
    reg = json.loads((ROOT / "real_data" / "registry.json").read_text(encoding="utf-8"))
    docs = [d for d in reg["source_document"] if d["data_source_id"] == "nabers-nmef"]
    errors, checked = [], 0

    def need(cond, msg):
        if not cond:
            errors.append(msg)

    for doc in docs:
        digest = hashlib.sha256(Path(xlsx).read_bytes()).hexdigest()
        if digest != doc["source_attributes"]["file_sha256"]:
            sys.exit(f"{xlsx} is not the file transcribed (SHA-256 {digest}, recorded {doc['source_attributes']['file_sha256']})")
        sheets = read_sheets(xlsx)
        intro, ef = sheets["Introduction"], sheets[doc["source_attributes"]["sheet"]]
        need(intro["C13"] == doc["version"], f"version {doc['version']} vs Introduction!C13 {intro['C13']}")
        published = (date(1899, 12, 30) + timedelta(days=int(float(intro["C14"])))).isoformat()
        need(published == doc["publication_date"], f"publication_date {doc['publication_date']} vs Introduction!C14 {published}")
        need("Default (uncertainty adjusted)" in ef["H9"] and "declared unit" in ef["H9"], f"column H is {ef['H9']!r}")
        need("Default (uncertainty adjusted)" in ef["L9"] and "kgCO2e/kg" in ef["L9"], f"column L is {ef['L9']!r}")

        for c in (c for c in reg["carbon_coefficient"] if c["source_document_id"] == doc["id"]):
            m = re.fullmatch(r'Sheet "(.+)", row (\d+)', c["source_record_id"])
            row = int(m.group(2))
            cell = lambda col: ef.get(f"{col}{row}", "").strip()  # noqa: E731
            sa = c["source_attributes"]
            where = f"row {row} ({c['material_id']})"
            need(m.group(1) == doc["source_attributes"]["sheet"], f"{where}: sheet name")
            need(c["source_record_name"] == f"{cell('A')}: {cell('B')}", f"{where}: name {c['source_record_name']!r}")
            decl_unit, unit, factor = UNITS[cell("E")]
            need(c["declared_unit"] == decl_unit and c["declared_quantity"] == 1, f"{where}: declared unit vs {cell('E')}")
            need(c["declared_value_unit"] == "kgCO2e", f"{where}: declared value unit")
            need(same_number(c["declared_value"], cell("H")), f"{where}: declared_value {c['declared_value']} vs H {cell('H')}")
            need(c["unit"] == unit and same_number(c["normalisation_factor"], factor), f"{where}: normalisation")
            need(same_number(c["gwp_value"], float(cell("H")) * factor), f"{where}: gwp_value {c['gwp_value']}")
            if cell("E") in ("tonne", "kg"):  # per-kg value published in column L must agree
                need(same_number(c["gwp_value"], cell("L")), f"{where}: gwp_value {c['gwp_value']} vs L {cell('L')}")
            need(sa["data_quality_rating"] == cell("F"), f"{where}: rating vs F {cell('F')}")
            need(same_number(sa["uncertainty_adjustment"], cell("G")), f"{where}: adjustment vs G {cell('G')}")
            need(same_number(sa["default_kgco2e_per_kg"], cell("L")), f"{where}: per kg vs L {cell('L')}")
            need(same_number(sa["upfront_carbon_storage_average_kgco2e_per_declared_unit"], cell("P")),
                 f"{where}: storage vs P {cell('P')}")
            conv, conv_unit = sa["conversion"].split(" ", 1)
            need(same_number(conv, cell("R")) and conv_unit == cell("S"), f"{where}: conversion vs R/S {cell('R')} {cell('S')}")
            need(sa["weighted_average_used"] == cell("U"), f"{where}: weighted average vs U {cell('U')}")
            need(sa.get("nabers_note", "") == cell("T"), f"{where}: note vs T")
            need(c["modules"] == ["A1", "A2", "A3"] and c["system_boundary"] == "cradle-to-gate", f"{where}: scope")
            need(c["geography_code"] == "AU", f"{where}: geography")
            checked += 1

    print(f"{checked} NABERS coefficients checked against {Path(xlsx).name}")
    print("errors:" if errors else "every field matches", *errors, sep="\n  ")
    return 1 if errors else 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    sys.exit(main(sys.argv[1]))
