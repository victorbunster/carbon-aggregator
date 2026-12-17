"""NABERS National Material Emission Factors database (official spreadsheet download).

    python -m ingestion run nabers --latest
    python -m ingestion run nabers --url "<official .xlsx URL from the publication page>"
    python -m ingestion run nabers --file "National material emission factors database - v2026.3.xlsx"

--latest reads the official publication page and downloads the newest
release it links to (the highest version in the spreadsheet's file name).

Imports column H, "Default (uncertainty adjusted)", the factor the file
recommends, as GWP-GHG for modules A1-A3. Each category ("<material type>:
<category>") is matched to a material through mappings/nabers.json; categories
named under "ignore" are skipped, and any other unknown category is staged
without a material for review.
"""
import html
import re
import urllib.parse

from ..records import Ignored, Record, UNIT_ALIASES, coefficient, number, uuid7
from ..retrieve import from_url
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
        parser.add_argument("--latest", action="store_true",
                            help="download the newest release linked from the official publication page")

    def options(self, args):
        return {**super().options(args), **({"latest": True} if getattr(args, "latest", False) else {})}

    def retrieve(self, args):
        if getattr(args, "latest", False):
            page = from_url(PUBLICATION_PAGE)
            args.url = list(args.url) + [latest_release_link(page.data.decode("utf-8", "replace"), PUBLICATION_PAGE)]
        return super().retrieve(args)


XLSX_LINK = re.compile(r"""href\s*=\s*["']([^"']+\.xlsx)["']""", re.IGNORECASE)
VERSION_IN_NAME = re.compile(r"v\s*(\d{4})\.(\d+)", re.IGNORECASE)


def latest_release_link(page_html, base_url):
    """The newest 'National material emission factors database' spreadsheet linked from the page."""
    found = []
    for href in XLSX_LINK.findall(page_html):
        url = urllib.parse.urljoin(base_url, html.unescape(href))
        name = urllib.parse.unquote(urllib.parse.urlparse(url).path.rsplit("/", 1)[-1])
        if "emission factors" not in name.lower():
            continue
        version = VERSION_IN_NAME.search(name)
        found.append(((int(version.group(1)), int(version.group(2))) if version else (0, 0), url))
    if not found:
        raise ValueError(f"no emission factors spreadsheet is linked from {base_url}: the page has changed")
    return max(found)[1]


def _num(text):
    return number(text) if text != "" else None
