"""NABERS National Material Emission Factors database (official spreadsheet download).

    python -m ingestion run nabers --url "<official .xlsx URL from the publication page>"
    python -m ingestion run nabers --file "National material emission factors database - v2026.3.xlsx"

Imports column H, "Default (uncertainty adjusted)", the factor the file
recommends, as GWP-GHG for modules A1-A3. Each category ("<material type>:
<category>") is matched to a material through mappings/nabers.json; categories
named under "ignore" are skipped, and any other unknown category is staged
without a material for review.
"""
from ..records import Ignored, Record, UNIT_ALIASES, coefficient, number, uuid7
from ..sources import excel_date, read_xlsx, rows_of
from .base import Connector, load_mapping

PUBLICATION_PAGE = "https://www.nabers.gov.au/publications/national-emission-factors-database"
SHEET = "Emission Factors database"
METHOD = ("NABERS upfront carbon emissions (A1-A3), from EN 15804 EPDs; "
          "biogenic carbon storage excluded (reported separately)")
HEADINGS = {"H": "Default (uncertainty adjusted)", "L": "Default (uncertainty adjusted)"}


class Nabers(Connector):
    name = "nabers"
    data_source_id = "nabers-nmef"
    description = "NABERS National Material Emission Factors (official spreadsheet)"

    def extract(self, item, args, reference):
        mapping = load_mapping("nabers.json")
        sheets = read_xlsx(item.data)
        intro, ef = sheets["Introduction"], sheets[SHEET]
        for col, text in HEADINGS.items():
            if text not in (ef.get(f"{col}9") or ""):
                raise ValueError(f"column {col} heading is {ef.get(f'{col}9')!r}, expected {text!r}: the layout has changed")
        version = (intro.get("C13") or "").strip()
        published = excel_date(intro["C14"]) if intro.get("C14") else None
        url = item.location if item.location.startswith("http") else (args.source_url or PUBLICATION_PAGE)
        document = {
            "id": uuid7(), "title": "National material emission factors database", "version": version,
            "publication_date": published, "valid_from": published, "url": url, "retrieved_at": item.retrieved_at,
            "source_attributes": {"publication_page": PUBLICATION_PAGE, "file_name": item.name, "file_sha256": item.sha256,
                                  "file_bytes": len(item.data), "sheet": SHEET,
                                  "value_column": "H, Upfront carbon emission - Default (uncertainty adjusted) (kgCO2e/declared unit)"},
            "notes": "Imported by the ingestion framework. Only the 'Default (uncertainty adjusted)' factors are imported, "
                     "as the file recommends. Upfront carbon storage (biogenic) is kept in each coefficient's source_attributes."}

        for row in rows_of(ef):
            if row < 10:
                continue
            cell = lambda col: (ef.get(f"{col}{row}") or "").strip()  # noqa: E731
            if not cell("A") or not cell("B") or not cell("H"):
                continue
            name = f"{cell('A')}: {cell('B')}"
            if name in mapping["ignore"]:
                yield Ignored(mapping["ignore"][name])
                continue
            rec = Record(external_id="NABERS-NMEF", version=version,
                         source_record_id=f'Sheet "{SHEET}", row {row}', gwp_indicator="GWP-GHG",
                         record_name=name, extraction_method="xlsx: column H", document=document, coefficient={})
            material = mapping["materials"].get(name)
            if material:
                rec.material_id, rec.match_method = material, "mapping: nabers.json"
            try:
                unit = UNIT_ALIASES.get(cell("E"))
                if unit is None:
                    raise ValueError(f"declared unit {cell('E')!r} is not recognised")
                attrs = {"data_quality_rating": cell("F"), "uncertainty_adjustment": _num(cell("G")),
                         "default_kgco2e_per_kg": _num(cell("L")),
                         "upfront_carbon_storage_average_kgco2e_per_declared_unit": _num(cell("P")),
                         "conversion": f"{_num(cell('R'))} {cell('S')}", "weighted_average_used": cell("U")}
                if cell("T"):
                    attrs["nabers_note"] = cell("T")
                rec.coefficient = coefficient(
                    source_record_name=name, geography_code="AU", characterisation_method=METHOD,
                    data_specificity="generic", declared_value=cell("H"), declared_unit=unit, source_attributes=attrs)
            except (ValueError, ArithmeticError) as err:
                rec.errors.append(f"row {row}: {err}")
            yield rec

    def add_arguments(self, parser):
        super().add_arguments(parser)
        parser.add_argument("--source-url", help="the official download URL of a --file (default: the publication page)")


def _num(text):
    return number(text) if text != "" else None
