"""Check the EPD records in real_data/registry.json against the EPD PDFs.

    python scripts/verify_epds.py "<folder holding the EPD PDFs>"

Download the PDFs first: each source document's url points to the file on
epd-australasia.com, and source_attributes.file_name gives its name. The script
needs pdftotext (Xpdf or Poppler) on the PATH. It refuses a file whose SHA-256
differs from the one recorded.

For each EPD it checks that the registration number and the expiry date appear
in the PDF. For each coefficient it reads the cited page of the PDF
(pdftotext -raw), checks that the context text is on that page, finds the
cited row label and takes the number at the cited position after it (the
A1-A3 column), and compares that number with declared_value; the IPCC AR5
value kept in source_attributes is checked the same way. It also checks that
gwp_value follows from declared_value. It writes nothing. Exit code 0 means
every field matches.
"""
import hashlib
import json
import re
import subprocess
import sys
from datetime import date
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
NUMBER = re.compile(r"-?\d+(?:\.\d+)?(?:E[+-]\d+)?")


def pages_of(pdf):
    out = subprocess.run(["pdftotext", "-raw", str(pdf), "-"], capture_output=True, text=True,
                         encoding="utf-8", errors="replace", check=True).stdout
    return [" ".join(p.split()) for p in out.split("\f")]  # whitespace collapsed, one string per page


def value_after(page_text, label, index):
    """The index-th number after the first occurrence of label, ignoring the unit text."""
    at = page_text.find(" ".join(label.split()))
    if at < 0:
        return None
    rest = page_text[at + len(" ".join(label.split())):][:600]
    rest = re.sub(r"CO\s?2\b|CO2|H\s?2\s?O|m3\b|m2\b|U-?235|CFC\s?-?11|PO\s?4|SO\s?2|NO\s?x", " ", rest)
    nums = NUMBER.findall(rest)
    return float(nums[index]) if len(nums) > index else None


def date_forms(iso):
    d = date.fromisoformat(iso)
    return {iso, f"{d.day}/{d.month}/{d.year}", f"{d.day:02d}-{d.month:02d}-{d.year}", f"{d.day}.{d.month}.{d.year}",
            f"{d.day:02d}.{d.month:02d}.{d.year}", f"{d.day:02d}/{d.month:02d}/{d.year}"}


def close(a, b):
    return a is not None and b is not None and abs(float(a) - float(b)) <= 1e-9 * max(abs(float(b)), 1.0)


def main(folder):
    reg = json.loads((ROOT / "real_data" / "registry.json").read_text(encoding="utf-8"))
    docs = [d for d in reg["source_document"] if d["data_source_id"] == "epd-australasia"]
    coefs = reg["carbon_coefficient"]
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
        reg_no = d["external_id"]
        short = re.sub(r"(EPD-IES-)0+", r"\1", reg_no)
        base = reg_no.split(":")[0]  # some PDFs print the number without its version suffix
        need(reg_no in whole or short in whole or reg_no.replace("EPD-IES-", "IES-EPD-") in whole or re.search(re.escape(base) + r"(?![\d])", whole),
             f"{reg_no}: registration number not found in {pdf.name}")
        need(any(f in whole for f in date_forms(d["valid_until"])), f"{reg_no}: valid_until {d['valid_until']} not found")
        for c in (c for c in coefs if c["source_document_id"] == d["id"]):
            s = c["source_attributes"]
            where = f"{reg_no} {c['source_record_name']} [{c['gwp_indicator']}]"
            page = pages[s["pdf_page"] - 1] if 0 < s["pdf_page"] <= len(pages) else ""
            need(" ".join(s["pdf_context"].split()) in page, f"{where}: context {s['pdf_context']!r} not on p. {s['pdf_page']}")
            got = value_after(page, s["pdf_row"], s["pdf_value_index"])
            need(close(c["declared_value"], got), f"{where}: declared_value {c['declared_value']} vs PDF {got} (p. {s['pdf_page']}, {s['pdf_row']!r})")
            need(c["source_record_id"] == f'p. {s["pdf_page"]}, row "{s["pdf_row"]}", A1-A3', f"{where}: source_record_id does not match the locator")
            expect = c["declared_value"] / c["declared_quantity"] * c["normalisation_factor"]
            need(close(c["gwp_value"], expect), f"{where}: gwp_value {c['gwp_value']} does not follow from the declared value")
            need(c["modules"] == ["A1", "A2", "A3"], f"{where}: modules")
            if "gwp_ghg_ipcc_ar5_kgco2e" in s:
                p5 = pages[s["ar5_pdf_page"] - 1]
                got5 = value_after(p5, s["ar5_pdf_row"], s["ar5_pdf_value_index"])
                need(close(s["gwp_ghg_ipcc_ar5_kgco2e"], got5), f"{where}: AR5 value {s['gwp_ghg_ipcc_ar5_kgco2e']} vs PDF {got5}")
            checked += 1

    print(f"{checked} EPD coefficients from {len(docs)} EPDs checked against the PDFs")
    print("errors:" if errors else "every field matches", *errors, sep="\n  ")
    return 1 if errors else 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    sys.exit(main(sys.argv[1]))
