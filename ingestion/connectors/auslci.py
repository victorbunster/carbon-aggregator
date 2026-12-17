"""AusLCI Carbon Emission Factors, construction spreadsheet.

    python -m ingestion run auslci --file AusLCI_CF_V48_Construction.xlsx --version V48

The spreadsheet download needs a free AusLCI account, so the connector reads a
file the maintainer downloaded while signed in; it never signs in itself.
Each process gives three coefficients, one per whole-carbon method:
CN (column H) as GWP-GHG, total (I) as GWP-total and fossil (J) as GWP-fossil.
The biogenic (K) and land use change (L) values go to source_attributes.
"""
import re

from ..records import Ignored, Record, UNIT_ALIASES, coefficient, number, uuid7
from ..sources import read_xlsx, rows_of
from .base import Connector, load_mapping

DOWNLOAD_PAGE = "https://www.auslci.com.au/emission-factors/download/construction/"
HEADINGS = {"A": "Process name", "B": "Unit", "H": "Climate change - CN", "I": "Climate change - total",
            "J": "Cllimate change - fossil", "K": "Climate change - biogenic", "L": "Climate change - land use change"}
COLUMNS = {"GWP-GHG": ("H", "Carbon Neutrality Assumption method (fossil and biogenic methane; biogenic CO2 excluded)"),
           "GWP-total": ("I", "Total Carbon method (fossil and biogenic, including biogenic methane)"),
           "GWP-fossil": ("J", "Fossil Carbon method (fossil sources only)")}


class AusLCI(Connector):
    name = "auslci"
    data_source_id = "auslci"
    description = "AusLCI Carbon Emission Factors, construction spreadsheet (downloaded with a free account)"

    def add_arguments(self, parser):
        parser.add_argument("--file", action="append", default=[], required=True,
                            help="the construction spreadsheet, downloaded while signed in to auslci.com.au")
        parser.add_argument("--version", help="the AusLCI release, e.g. V48 (default: read from the file name)")
        parser.set_defaults(url=[])  # no automated download: the file needs a signed-in account

    def extract(self, item, args, reference):
        mapping = load_mapping("auslci.json")
        sheet_name = mapping["sheet"]
        sheet = read_xlsx(item.data)[sheet_name]
        for col, text in HEADINGS.items():
            if (sheet.get(f"{col}1") or "").strip() != text:
                raise ValueError(f"column {col} heading is {sheet.get(f'{col}1')!r}, expected {text!r}: the layout has changed")
        version = args.version or _version_from(item.name)
        if not version:
            raise ValueError("give --version: the release cannot be read from the file name")
        document = {
            "id": uuid7(), "title": "AusLCI Carbon Emission Factors for the construction industry (AusLCI-CEF)",
            "version": version, "url": DOWNLOAD_PAGE, "retrieved_at": item.retrieved_at,
            "source_attributes": {"file_name": item.name, "file_sha256": item.sha256, "file_bytes": len(item.data),
                                  "sheet": sheet_name, "download": "Requires a free AusLCI account"},
            "notes": "Imported by the ingestion framework. Each process gives three coefficients: CN (GWP-GHG), total "
                     "(GWP-total) and fossil (GWP-fossil); the biogenic and land use change columns are kept in source_attributes."}

        for row in rows_of(sheet)[1:]:
            cell = lambda col: (sheet.get(f"{col}{row}") or "").strip()  # noqa: E731
            name = cell("A")
            if not name:
                continue
            if cell("C") in mapping["ignore_process_types"] or cell("D") in mapping["ignore_categories"]:
                yield Ignored(f"{cell('C')} / {cell('D')} process")
                continue
            if name in mapping["ignore"]:
                yield Ignored(mapping["ignore"][name])
                continue
            material = mapping["materials"].get(name)
            for indicator, (col, method) in COLUMNS.items():
                rec = Record(external_id="AUSLCI-CEF-CONSTRUCTION", version=version,
                             source_record_id=f'Sheet "{sheet_name}", row {row}', gwp_indicator=indicator,
                             record_name=name, extraction_method=f"xlsx: column {col}", document=document, coefficient={})
                if material:
                    rec.material_id, rec.match_method = material, "mapping: auslci.json"
                try:
                    unit = UNIT_ALIASES.get(cell("B"))
                    if unit is None:
                        raise ValueError(f"process unit {cell('B')!r} is not a material unit")
                    rec.coefficient = coefficient(
                        source_record_name=name, geography_code="AU",
                        characterisation_method=f"AusLCI Carbon Emission Factors {version}, {method}",
                        data_specificity="industry-average", declared_value=cell(col), declared_unit=unit,
                        source_attributes={"auslci_column": HEADINGS[col], "biogenic_kgco2e": number(cell("K")),
                                           "land_use_change_kgco2e": number(cell("L"))})
                    if rec.coefficient["declared_value"] is None:
                        raise ValueError(f"column {col} is {cell(col)!r}, not a number")
                except (ValueError, ArithmeticError) as err:
                    rec.errors.append(f"row {row}: {err}")
                yield rec


def _version_from(file_name):
    m = re.search(r"_(V\d+)_", file_name)
    return m.group(1) if m else None

