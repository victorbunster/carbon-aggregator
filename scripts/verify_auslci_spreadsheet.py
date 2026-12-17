"""Check the AusLCI spreadsheet records in real_data/registry.json against the file.

    python scripts/verify_auslci_spreadsheet.py "<path to AusLCI_CF_V48_Construction.xlsx>"

The file is downloaded from auslci.com.au with a free account (the URL is in
the source document record). The script refuses a file whose SHA-256 differs
from the one recorded. For each coefficient it reads the cited row of the sheet
"CF Emissions - Construction" and compares the process name, unit, the value
for the coefficient's indicator (CN for GWP-GHG, total for GWP-total, fossil for
GWP-fossil), and the biogenic and land use change values kept in
source_attributes. It also checks the column headings and the release month on
the Details sheet. It writes nothing. Exit code 0 means every field matches.

Standard library only.
"""
import hashlib
import json
import re
import sys
import zipfile
from pathlib import Path
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
NS = "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}"
REL = "{http://schemas.openxmlformats.org/officeDocument/2006/relationships}id"
INDICATOR_COLUMN = {"GWP-GHG": "H", "GWP-total": "I", "GWP-fossil": "J"}
HEADINGS = {"A": "Process name", "B": "Unit", "H": "Climate change - CN", "I": "Climate change - total",
            "J": "Cllimate change - fossil", "K": "Climate change - biogenic", "L": "Climate change - land use change"}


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


def same(record_value, cell):
    try:
        return abs(float(record_value) - float(cell)) <= 1e-9 * max(abs(float(cell)), 1e-12) + 1e-15
    except (TypeError, ValueError):
        return False


def main(xlsx):
    reg = json.loads((ROOT / "real_data" / "registry.json").read_text(encoding="utf-8"))
    doc = next(d for d in reg["source_document"] if d["external_id"] == "AUSLCI-CEF-CONSTRUCTION")
    digest = hashlib.sha256(Path(xlsx).read_bytes()).hexdigest()
    if digest != doc["source_attributes"]["file_sha256"]:
        sys.exit(f"{xlsx} is not the file transcribed (SHA-256 {digest}, recorded {doc['source_attributes']['file_sha256']})")
    sheets = read_sheets(xlsx)
    sheet = sheets[doc["source_attributes"]["sheet"]]
    errors, checked = [], 0

    def need(cond, msg):
        if not cond:
            errors.append(msg)

    for col, heading in HEADINGS.items():
        need(sheet.get(f"{col}1", "").strip() == heading, f"heading {col}1 is {sheet.get(f'{col}1')!r}, expected {heading!r}")
    need(sheets["Details"].get("C18", "").strip() == "May, 2026", "release month on Details!C18")
    need("V48" in sheets["Details"].get("C17", ""), "version on Details!C17")

    for c in (c for c in reg["carbon_coefficient"] if c["source_document_id"] == doc["id"]):
        m = re.fullmatch(r'Sheet "(.+)", row (\d+)', c["source_record_id"])
        row = int(m.group(2))
        cell = lambda col: sheet.get(f"{col}{row}", "").strip()  # noqa: E731
        sa = c["source_attributes"]
        where = f"row {row} {c['source_record_name']} [{c['gwp_indicator']}]"
        need(m.group(1) == doc["source_attributes"]["sheet"], f"{where}: sheet name")
        need(c["source_record_name"] == cell("A"), f"{where}: process name vs {cell('A')!r}")
        need(c["declared_unit"] == c["unit"] == cell("B") and c["declared_quantity"] == 1, f"{where}: unit vs {cell('B')}")
        need(cell("G") == "AusLCI V48", f"{where}: database source {cell('G')!r}")
        col = INDICATOR_COLUMN[c["gwp_indicator"]]
        need(same(c["declared_value"], cell(col)) and same(c["gwp_value"], cell(col)),
             f"{where}: value {c['declared_value']} vs {col} {cell(col)}")
        need(sa.get("auslci_column") == HEADINGS[col], f"{where}: auslci_column")
        need(same(sa["biogenic_kgco2e"], cell("K")), f"{where}: biogenic {sa['biogenic_kgco2e']} vs K {cell('K')}")
        need(same(sa["land_use_change_kgco2e"], cell("L")), f"{where}: land use change {sa['land_use_change_kgco2e']} vs L {cell('L')}")
        need(c["modules"] == ["A1", "A2", "A3"] and c["geography_code"] == "AU", f"{where}: scope or geography")
        checked += 1

    print(f"{checked} AusLCI coefficients checked against {Path(xlsx).name}")
    print("errors:" if errors else "every field matches", *errors, sep="\n  ")
    return 1 if errors else 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    sys.exit(main(sys.argv[1]))
