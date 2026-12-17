"""Synthetic source files for the ingestion tests (no network, no real downloads)."""
import re
import zipfile
from io import BytesIO
from xml.sax.saxutils import escape

NABERS_H9 = "Upfront carbon emission - Default (uncertainty adjusted) (kgCO2e/declared unit)"
NABERS_L9 = "Upfront carbon emission - Default (uncertainty adjusted) (kgCO2e/kg)"
AUSLCI_HEADINGS = {"A": "Process name", "B": "Unit", "C": "Process type", "D": "Category", "H": "Climate change - CN",
                   "I": "Climate change - total", "J": "Cllimate change - fossil", "K": "Climate change - biogenic",
                   "L": "Climate change - land use change"}


def _write(zf, name, data):
    """A zip member with a fixed timestamp, so the same content always gives the same bytes (and hash)."""
    zf.writestr(zipfile.ZipInfo(name, (2020, 1, 1, 0, 0, 0)), data)


def make_xlsx(sheets):
    """A minimal .xlsx: {sheet name: {cell ref: value}}; numbers become numeric cells, text inline strings."""
    buf = BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        _write(zf, "[Content_Types].xml", '<?xml version="1.0"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>')
        sheet_entries, rels = [], []
        for i, (name, cells) in enumerate(sheets.items(), 1):
            sheet_entries.append(f'<sheet name="{escape(name)}" sheetId="{i}" r:id="rId{i}"/>')
            rels.append(f'<Relationship Id="rId{i}" Target="worksheets/sheet{i}.xml" '
                        'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"/>')
            rows = {}
            for ref, value in cells.items():
                rows.setdefault(int(re.sub(r"\D", "", ref)), []).append((ref, value))
            xml_rows = []
            for r in sorted(rows):
                xml_cells = []
                for ref, value in rows[r]:
                    if isinstance(value, (int, float)):
                        xml_cells.append(f'<c r="{ref}"><v>{value}</v></c>')
                    else:
                        xml_cells.append(f'<c r="{ref}" t="inlineStr"><is><t>{escape(str(value))}</t></is></c>')
                xml_rows.append(f'<row r="{r}">{"".join(xml_cells)}</row>')
            _write(zf, f"xl/worksheets/sheet{i}.xml",
                       '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
                       f'<sheetData>{"".join(xml_rows)}</sheetData></worksheet>')
        _write(zf, "xl/workbook.xml",
                   '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
                   'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
                   f'<sheets>{"".join(sheet_entries)}</sheets></workbook>')
        _write(zf, "xl/_rels/workbook.xml.rels",
                   '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                   f'{"".join(rels)}</Relationships>')
    return buf.getvalue()


def nabers_xlsx(version="2099.1", serial=73051, rows=None):
    """A NABERS-shaped workbook. rows: list of (type, category, declared unit, default value)."""
    rows = rows if rows is not None else [
        ("Asphalt", "Asphalt", "tonne", 120.5),                    # mapped, per tonne
        ("Concrete in-situ", "≤10 MPa", "m³", 300),                # mapped, per m3
        ("Mystery", "Unknown material", "kg", 1.5),                # not in the mapping: review queue
        ("Aggregate", "Stabilised sand", "tonne", 20),             # listed under ignore
        ("Aggregate", "Quarried fill and base material", "litre", 3),  # bad unit: rejected
    ]
    ef = {"H9": NABERS_H9, "L9": NABERS_L9, "A8": "Material type"}
    for i, (a, b, unit, value) in enumerate(rows, 10):
        ef.update({f"A{i}": a, f"B{i}": b, f"E{i}": unit, f"F{i}": "Tier 3", f"G{i}": 1.1, f"H{i}": value,
                   f"L{i}": value / 1000 if unit == "tonne" else value, f"P{i}": 0, f"R{i}": 1000, f"S{i}": "kg/tonne",
                   f"U{i}": "No"})
    return make_xlsx({"Introduction": {"C13": version, "C14": serial}, "Emission Factors database": ef})


def auslci_xlsx():
    s = {f"{c}1": t for c, t in AUSLCI_HEADINGS.items()}
    rows = [("Asphalt, hot mix, 2% virgin bitumen, at plant", "kg", "Material", "Construction", 0.051, 0.052, 0.050, 0.000161, 3.24e-05),
            ("Electricity, high voltage, Victoria", "kWh", "Energy", "Electricity country mix", 1.1, 1.1, 1.1, 0, 0),
            ("Concrete, novel mix, at plant", "m3", "Material", "Construction", 250, 251, 249, 1, 0)]
    for i, (a, b, c, d, h, i_, j, k, l_) in enumerate(rows, 2):
        s.update({f"A{i}": a, f"B{i}": b, f"C{i}": c, f"D{i}": d, f"H{i}": h, f"I{i}": i_, f"J{i}": j, f"K{i}": k, f"L{i}": l_})
    return make_xlsx({"CF Emissions - Construction": s})


# Text of PDF pages as pdftotext -raw gives them (whitespace collapsed).
EPD_PAGES = [
    "Environmental Product Declaration Reinforcing bar (500N) EPD-IES-0025330:003 Declaration owner InfraBuild Australia Pty Ltd "
    "Date of publication 2027-03-01 Valid until 2032-02-28 EN 15804+A2 PCR 2019:14 Construction products verification",
    "Declared unit The declared unit for the EPD is 1 tonne (t) of product ready for dispatch.",
    "Results for 1 tonne of 500N reinforcing bar Indicator Unit A1-A3 GWP-total kg CO2-eq. 1.05E+03 4.0E+00 "
    "GWP-GHG kg CO2-eq. 1.04E+03 4.0E+00",
]
PCF_PAGES = [
    "Independently Verified Product Carbon Footprint (PCF) Full Report Publication date March 02, 2027 Valid until March 02, 2032",
    "Declaration owner EXAMPLE BRICKS PTY LTD Company description - Manufacturing location Example VIC, Australia This document "
    "Product name Example Red Brick SKU - Description Clay fired brick Net weight (kg) per declared unit 1,000.00 "
    "Product Category Rules (PCR) EN 15804+A2:2019 This PCF report Reviewed and verified by Rebuilt",
    "Total upfront carbon (Fossil) (A1-A3) 250.50 Carbon Footprint kg CO2e /tonne "
    "Type A1 (kgCO2e) A2 (kgCO2e) A3 (kgCO2e) Fossil 10.00 20.00 220.50 Biogenic 0.00 0.00 -1.00 Luluc < 0.01 0.00 < 0.01 "
    "Total (kgCO2e) 10.00 Total (kgCO2e) 20.00 Total (kgCO2e) 219.50",
]
