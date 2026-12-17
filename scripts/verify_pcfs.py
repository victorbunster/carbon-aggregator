"""Check the Rebuilt PCF records in real_data/registry.json against the PCF reports.

    python scripts/verify_pcfs.py "<folder holding the PCF PDFs>"

Download the reports first: each source document's url points to the PDF on
Rebuilt's file host, and source_attributes.file_name gives its name. The script
needs pdftotext (Xpdf or Poppler) on the PATH. It refuses a file whose SHA-256
differs from the one recorded.

For each report it checks the product name, the declaration owner, the PCR,
the publication date and the valid-until date. For each coefficient it reads
the cited page (pdftotext -raw), checks the context, takes the number after
the headline row "Total upfront carbon (Fossil) (A1-A3)" and the declared unit
after it ("kg CO2e /tonne", "/kg" or "/m3"), and compares them with
declared_value and declared_unit. It also re-reads the per-stage table
(fossil, biogenic, luluc and total for A1, A2, A3) kept in source_attributes
from its own cited page,
and checks that gwp_value follows from declared_value. It writes nothing.
Exit code 0 means every field matches.
"""
import hashlib
import json
import re
import subprocess
import sys
from datetime import date
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
UNITS = {"tonne": "t", "kg": "kg", "m3": "m3", "m2": "m2"}
CELL = r"(< 0\.01|-?[\d,]+\.\d+)"


def pages_of(pdf):
    out = subprocess.run(["pdftotext", "-raw", str(pdf), "-"], capture_output=True, text=True,
                         encoding="utf-8", errors="replace", check=True).stdout
    return [" ".join(p.split()) for p in out.split("\f")]


def long_date(iso):
    d = date.fromisoformat(iso)
    return f"{d.strftime('%B')} {d.day:02d}, {d.year}"


def close(a, b):
    return a is not None and b is not None and abs(float(a) - float(b)) <= 1e-9 * max(abs(float(b)), 1.0)


def main(folder):
    reg = json.loads((ROOT / "real_data" / "registry.json").read_text(encoding="utf-8"))
    docs = [d for d in reg["source_document"] if d["data_source_id"] == "rebuilt"]
    products = {p["id"]: p for p in reg["product"]}
    errors, checked = [], 0

    def need(cond, msg):
        if not cond:
            errors.append(msg)

    for d in docs:
        sa = d["source_attributes"]
        pdf = Path(folder) / sa["file_name"]
        if not pdf.exists():
            errors.append(f"{d['external_id']}: {pdf} not found")
            continue
        digest = hashlib.sha256(pdf.read_bytes()).hexdigest()
        if digest != sa["file_sha256"]:
            errors.append(f"{d['external_id']}: {pdf.name} is not the file transcribed (SHA-256 {digest})")
            continue
        pages = pages_of(pdf)
        whole = " ".join(pages)
        name = d["external_id"]
        need(f"Publication date {long_date(d['publication_date'])}" in whole, f"{name}: publication date {d['publication_date']} not found")
        need(f"Valid until {long_date(d['valid_until'])}" in whole, f"{name}: valid_until {d['valid_until']} not found")
        need(f"Product Category Rules (PCR) {d['pcr']}" in whole, f"{name}: PCR {d['pcr']!r} not found")
        need(sa["declaration_owner"].upper() in whole.upper(), f"{name}: declaration owner {sa['declaration_owner']!r} not found")
        for c in (c for c in reg["carbon_coefficient"] if c["source_document_id"] == d["id"]):
            s = c["source_attributes"]
            where = f"{name} {c['source_record_name']}"
            page = pages[s["pdf_page"] - 1] if 0 < s["pdf_page"] <= len(pages) else ""
            product_name = products[c["product_id"]]["name"]
            need(product_name.split(" (")[0].split(" structural")[0] in whole, f"{where}: product name not found in the report")
            need(s["pdf_context"] in page, f"{where}: context {s['pdf_context']!r} not on p. {s['pdf_page']}")
            m = re.search(re.escape(s["pdf_row"]) + r" (-?[\d,]+\.\d+) Carbon Footprint kg CO2e ?/ ?(\w+)", page)
            got = float(m.group(1).replace(",", "")) if m else None
            need(close(c["declared_value"], got), f"{where}: declared_value {c['declared_value']} vs PDF {got}")
            need(m is not None and UNITS.get(m.group(2)) == c["declared_unit"],
                 f"{where}: declared_unit {c['declared_unit']} vs PDF {m.group(2) if m else None}")
            need(c["source_record_id"] == f'p. {s["pdf_page"]}, row "{s["pdf_row"]}", A1-A3', f"{where}: source_record_id does not match the locator")
            need(c["gwp_indicator"] == "GWP-fossil" and "(Fossil)" in s["pdf_row"], f"{where}: indicator is not the fossil headline")
            need(close(c["gwp_value"], c["declared_value"] / c["declared_quantity"] * c["normalisation_factor"]),
                 f"{where}: gwp_value {c['gwp_value']} does not follow from the declared value")
            need(c["modules"] == ["A1", "A2", "A3"], f"{where}: modules")
            st = re.search(r"Type A1 \(kgCO2e\) A2 \(kgCO2e\) A3 \(kgCO2e\) Fossil " + " ".join([CELL] * 3) + " Biogenic " + " ".join([CELL] * 3)
                           + " Luluc " + " ".join([CELL] * 3) + "".join([r" Total \(kgCO2e\) " + CELL] * 3), pages[s["stage_pdf_page"] - 1])
            rows = s["stage_rows_a1_a2_a3_kgco2e"]
            expect = rows["Fossil"] + rows["Biogenic"] + rows["Luluc"] + rows["Total"]
            need(st is not None and list(st.groups()) == expect,
                 f"{where}: stage table {expect} vs PDF {list(st.groups()) if st else None}")
            checked += 1

    print(f"{checked} PCF coefficients from {len(docs)} reports checked against the PDFs")
    print("errors:" if errors else "every field matches", *errors, sep="\n  ")
    return 1 if errors else 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    sys.exit(main(sys.argv[1]))
