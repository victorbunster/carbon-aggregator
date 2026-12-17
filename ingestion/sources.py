"""Readers for source file formats: spreadsheets (.xlsx) and PDF text (standard library and pdftotext)."""
import os
import re
import shutil
import subprocess
import tempfile
import zipfile
from datetime import date, timedelta
from io import BytesIO
from pathlib import Path
import xml.etree.ElementTree as ET

NS = "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}"
REL = "{http://schemas.openxmlformats.org/officeDocument/2006/relationships}id"
# numbers as the stage 5 transcriptions counted them (pdf_value_index refers to this)
NUMBER = re.compile(r"-?\d+(?:\.\d+)?(?:E[+-]\d+)?")


def read_xlsx(data):
    """{sheet name: {cell ref: value as text}} from .xlsx bytes."""
    z = zipfile.ZipFile(BytesIO(data))
    names = set(z.namelist())
    shared = []
    if "xl/sharedStrings.xml" in names:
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
            if c.get("t") == "inlineStr":
                cells[c.get("r")] = "".join(t.text or "" for t in c.iter(NS + "t"))
            elif v is not None:
                cells[c.get("r")] = shared[int(v.text)] if c.get("t") == "s" else v.text
        out[sheet.get("name")] = cells
    return out


def rows_of(cells):
    """Sorted row numbers present in a sheet's cells."""
    return sorted({int(re.sub(r"\D", "", ref)) for ref in cells})


def excel_date(serial):
    return (date(1899, 12, 30) + timedelta(days=int(float(serial)))).isoformat()


def pdf_pages(path):
    """Text of each page of a PDF (pdftotext -raw keeps each row label with its numbers), whitespace collapsed."""
    tool = os.environ.get("PDFTOTEXT") or shutil.which("pdftotext")
    if not tool:
        raise RuntimeError("pdftotext was not found: install Poppler or Xpdf, or set PDFTOTEXT")
    out = subprocess.run([tool, "-raw", str(path), "-"], capture_output=True, text=True, encoding="utf-8",
                         errors="replace", check=True).stdout
    return [" ".join(p.split()) for p in out.split("\f")]


def pdf_pages_of(retrieved):
    if retrieved.path:
        return pdf_pages(retrieved.path)
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "document.pdf"
        path.write_bytes(retrieved.data)
        return pdf_pages(path)


UNIT_TEXT = re.compile(r"CO\s?2\b|CO2|H\s?2\s?O|m3\b|m2\b|U-?235|CFC\s?-?11|PO\s?4|SO\s?2|NO\s?x")


def number_after(page, label, index=0, window=600):
    """The index-th number after the first occurrence of label on a page (unit text such as CO2 ignored)."""
    label = " ".join(label.split())
    at = page.find(label)
    if at < 0:
        return None
    rest = UNIT_TEXT.sub(" ", page[at + len(label):][:window])
    found = NUMBER.findall(rest)
    return found[index] if len(found) > index else None
