"""Rebuilt verified Product Carbon Footprints (example PCF importer).

    python -m ingestion run rebuilt-pcf --dir "<folder of PCF report PDFs>"
    python -m ingestion run rebuilt-pcf --report a7027aea-ada6-4bd6-92f0-709bfea5a2e8 [--report ...]
    python -m ingestion run rebuilt-pcf --mapped     (every report in mappings/rebuilt_pcf.json)

Rebuilt publishes every verified PCF report on its marketplace (terms cl. 12).
The connector reads reports supplied locally, or fetches named reports from
Rebuilt's published-report file host, one by one. It does not crawl or scrape
the marketplace; the report ids are curated by a maintainer (and kept in
mappings/rebuilt_pcf.json once mapped).

Each report gives one coefficient: the headline "Total upfront carbon (Fossil)
(A1-A3)", as GWP-fossil. The per-stage table (fossil, biogenic, luluc and
total for A1, A2 and A3) is kept in source_attributes. Values extracted from a
PDF always need review before they are published.
"""
import re
from datetime import datetime
from pathlib import Path

from ..records import Ignored, Record, UNIT_ALIASES, coefficient, uuid7
from ..retrieve import from_file, from_url
from ..sources import pdf_pages_of
from .base import Connector, load_mapping

ROW = "Total upfront carbon (Fossil) (A1-A3)"
CELL = r"(< 0\.01|-?[\d,]+\.\d+)"
STAGES = re.compile(r"Type A1 \(kgCO2e\) A2 \(kgCO2e\) A3 \(kgCO2e\) Fossil " + " ".join([CELL] * 3) + " Biogenic "
                    + " ".join([CELL] * 3) + " Luluc " + " ".join([CELL] * 3) + "".join([r" Total \(kgCO2e\) " + CELL] * 3))
METHOD = "EN 15804+A2 GWP-fossil, as reported in the Rebuilt PCF (ISO 14067)"
STANDARD = "ISO 14067 (verified by Rebuilt to ISO 14064-3, limited assurance)"
REPORT_ID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")


def long_date(text):
    return datetime.strptime(text, "%B %d, %Y").date().isoformat() if text else None


def after(pattern, text):
    m = re.search(pattern, text)
    return m.group(1).strip() if m else None


class RebuiltPCF(Connector):
    name = "rebuilt-pcf"
    data_source_id = "rebuilt"
    description = "Rebuilt verified PCF reports (local PDFs or named published reports)"

    def add_arguments(self, parser):
        parser.add_argument("--dir", help="a folder of PCF report PDFs (named <report id>.pdf)")
        parser.add_argument("--file", action="append", default=[], help="a PCF report PDF (repeatable)")
        parser.add_argument("--report", action="append", default=[],
                            help="a report id to fetch from Rebuilt's published-report host (repeatable)")
        parser.add_argument("--mapped", action="store_true",
                            help="fetch every report curated in mappings/rebuilt_pcf.json (to detect revisions)")
        parser.set_defaults(url=[])

    def options(self, args):
        return {k: v for k, v in vars(args).items() if k in ("dir", "file", "report", "mapped") and v}

    def retrieve(self, args):
        mapping = load_mapping("rebuilt_pcf.json")
        items = [from_file(f) for f in args.file]
        if args.dir:
            items += [from_file(f) for f in sorted(Path(args.dir).glob("*.pdf"))]
        reports = list(args.report)
        if getattr(args, "mapped", False):
            reports += [r for r in mapping["reports"] if r not in reports]
        for report in reports:
            if not REPORT_ID.match(report):
                raise ValueError(f"{report!r} is not a Rebuilt report id")
            items.append(from_url(mapping["report_url"].format(id=report)))
        if not items:
            raise ValueError("give --dir, --file, --report or --mapped")
        return items

    def extract(self, item, args, reference):
        mapping = load_mapping("rebuilt_pcf.json")
        report_id = Path(item.name).stem
        if report_id in mapping.get("ignore", {}):
            yield Ignored(mapping["ignore"][report_id])
            return
        known = mapping["reports"].get(report_id, {})
        pages = pdf_pages_of(item)
        whole = " ".join(pages)
        owner = after(r"Declaration owner (.+?) Company description", whole)
        product = known.get("product") or after(r"Product name (.+?) SKU", whole)
        published = long_date(after(r"Publication date (\w+ \d{2}, \d{4})", whole))
        document = {
            "id": uuid7(),
            "title": known.get("title") or f"{product}: Independently Verified Product Carbon Footprint (PCF) Full Report",
            "version": published, "standard": STANDARD,
            "pcr": after(r"Product Category Rules \(PCR\) (EN 15804\+A2:\d{4})", whole),
            "third_party_verified": "Reviewed and verified by Rebuilt" in whole,
            "publication_date": published, "valid_from": published,
            "valid_until": long_date(after(r"Valid until (\w+ \d{2}, \d{4})", whole)),
            "url": mapping["report_url"].format(id=report_id), "retrieved_at": item.retrieved_at,
            "source_attributes": {"file_name": item.name, "file_sha256": item.sha256, "file_bytes": len(item.data),
                                  "rebuilt_product_page": known.get("product_page"), "plant": known.get("plant"),
                                  "declaration_owner": owner,
                                  "manufacturing_location": after(r"Manufacturing location (.+?)(?: This document| Report information|$)", whole)},
            "notes": known.get("notes") or "Imported by the ingestion framework. Rebuilt reports carry no registration "
                                           "number; the report's file id is used."}
        rec = Record(external_id=f"rebuilt-pcf-{report_id}", version=published or "?",
                     source_record_id="?", gwp_indicator="GWP-fossil", record_name=product or item.name,
                     extraction_method="pdf-text: headline row" + (" (mapped report)" if known else ""),
                     requires_review=True, document=document, coefficient={},
                     product={"id": uuid7(), "name": product, "product_code": None, "description": known.get("description")},
                     manufacturer={"id": uuid7(), "name": known.get("manufacturer") or owner, "country_code": "AU"})
        if known:
            rec.material_id, rec.match_method = known["material_id"], "mapping: rebuilt_pcf.json"
        else:
            text = f"{product} {after(r'Description (.+?) Net weight', whole) or ''}".lower()
            for rule in mapping["material_rules"]:
                if all(word in text for word in rule["all"]):
                    rec.material_id, rec.match_method = rule["material_id"], "rule: rebuilt_pcf.json material_rules"
                    break
        if not product or not rec.manufacturer["name"]:
            rec.errors.append("product name or declaration owner not found in the report")
        for page_no, page in enumerate(pages, 1):
            m = re.search(re.escape(ROW) + r" (-?[\d,]+\.\d+) Carbon Footprint kg CO2e ?/ ?(\w+)", page)
            if m:
                break
        else:
            rec.errors.append(f"headline row {ROW!r} not found")
            yield rec
            return
        rec.source_record_id = f'p. {page_no}, row "{ROW}", A1-A3'
        unit = UNIT_ALIASES.get(m.group(2))
        stage_page = known.get("stage_page") or next((i for i, p in enumerate(pages, 1) if STAGES.search(p)), None)
        stages = STAGES.search(pages[stage_page - 1]) if stage_page else None
        attrs = {"pdf_page": page_no, "pdf_row": ROW, "pdf_value_index": 0,
                 "pdf_context": known.get("context") or product}
        if stages:
            g = list(stages.groups())
            attrs.update(stage_rows_a1_a2_a3_kgco2e={"Fossil": g[0:3], "Biogenic": g[3:6], "Luluc": g[6:9], "Total": g[9:12]},
                         stage_note=f"Per-stage results as printed in 'Carbon intensity by life cycle stage' (p. {stage_page}); "
                                    "the report gives no single A1-A3 GWP-total.",
                         stage_pdf_page=stage_page)
        if unit is None:
            rec.errors.append(f"declared unit {m.group(2)!r} is not recognised")
        else:
            rec.coefficient = coefficient(
                source_record_name=known.get("record_name") or product, geography_code=known.get("geography_code", "AU"),
                characterisation_method=METHOD, data_specificity=known.get("data_specificity", "manufacturer-average"),
                declared_value=m.group(1).replace(",", ""), declared_unit=unit,
                source_url=known.get("product_page"), source_attributes=attrs)
        yield rec
