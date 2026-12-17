"""Check the AusLCI records in real_data/registry.json against the AusLCI website.

    python scripts/verify_auslci_browse.py

For each AusLCI process transcribed from the browse table (source document
AUSLCI-EF), the script searches the public
browse table (https://www.auslci.com.au/emission-factors/browse/) for the
process name and compares the published row with every transcribed field:
unit, the Carbon neutrality, Total and Fossil values (GWP-GHG, GWP-total and
GWP-fossil coefficients), and the Biogenic and Land use change values kept in
source_attributes. It sends one request per process, a second apart, and
writes nothing. Exit code 0 means every field matches.

The table shows values to 2 decimal places, so this check confirms the
transcription of the displayed values. If AusLCI publishes a new release,
differences are expected: transcribe the new release as a new source document.

Standard library only.
"""
import html
import json
import re
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BROWSE = "https://www.auslci.com.au/emission-factors/browse/"
COLUMNS = ["Process", "Unit", "Type", "Category", "Carbon neutrality", "Total", "Fossil", "Biogenic", "Land use change"]
INDICATOR_COLUMN = {"GWP-GHG": "Carbon neutrality", "GWP-total": "Total", "GWP-fossil": "Fossil"}


def fetch_rows(process):
    """Rows of the browse table matching a search for the process name."""
    url = BROWSE + "?" + urllib.parse.urlencode({"q": process})
    req = urllib.request.Request(url, headers={"User-Agent": "carbon-aggregator-verifier/1.0"})
    page = urllib.request.urlopen(req, timeout=30).read().decode("utf-8")
    body = re.search(r"<tbody>(.*?)</tbody>", page, re.S)
    rows = []
    for tr in re.findall(r"<tr>(.*?)</tr>", body.group(1) if body else "", re.S):
        cells = [html.unescape(re.sub(r"<[^>]+>", " ", td)) for td in re.findall(r"<td[^>]*>(.*?)</td>", tr, re.S)]
        rows.append(dict(zip(COLUMNS, (" ".join(c.split()) for c in cells))))
    return rows


def same(record_value, shown):
    return shown not in ("", "n/a") and abs(float(record_value) - float(shown)) < 1e-9


def main():
    reg = json.loads((ROOT / "real_data" / "registry.json").read_text(encoding="utf-8"))
    docs = {d["id"] for d in reg["source_document"] if d["external_id"] == "AUSLCI-EF"}  # the browse-table document
    by_process = {}
    for c in reg["carbon_coefficient"]:
        if c["source_document_id"] in docs:
            by_process.setdefault(c["source_record_name"], []).append(c)

    errors, checked = [], 0
    for process, coefs in sorted(by_process.items()):
        # the Process cell also holds the AusLCI category path, so match on its start
        rows = [r for r in fetch_rows(process) if r["Process"] == process or r["Process"].startswith(process + " ")]
        time.sleep(1)
        if len(rows) != 1:
            errors.append(f"{process}: expected one row on the browse table, found {len(rows)}")
            continue
        row = rows[0]
        for c in coefs:
            col = INDICATOR_COLUMN[c["gwp_indicator"]]
            sa = c["source_attributes"]
            where = f"{process} [{c['gwp_indicator']}]"
            if c["source_record_id"] != f'Process "{process}"':
                errors.append(f"{where}: source_record_id")
            if not (c["declared_unit"] == row["Unit"] == c["unit"] and c["declared_quantity"] == 1):
                errors.append(f"{where}: unit {c['declared_unit']} vs {row['Unit']}")
            if not (same(c["declared_value"], row[col]) and same(c["gwp_value"], row[col])):
                errors.append(f"{where}: value {c['declared_value']} vs {col} {row[col]}")
            if sa.get("auslci_column") != col:
                errors.append(f"{where}: auslci_column")
            if not same(sa["biogenic_kgco2e"], row["Biogenic"]):
                errors.append(f"{where}: biogenic {sa['biogenic_kgco2e']} vs {row['Biogenic']}")
            if not same(sa["land_use_change_kgco2e"], row["Land use change"]):
                errors.append(f"{where}: land use change {sa['land_use_change_kgco2e']} vs {row['Land use change']}")
            if c["modules"] != ["A1", "A2", "A3"] or c["geography_code"] != "AU":
                errors.append(f"{where}: scope or geography")
            checked += 1

    print(f"{checked} AusLCI coefficients ({len(by_process)} processes) checked against {BROWSE}")
    print("errors:" if errors else "every field matches", *errors, sep="\n  ")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
