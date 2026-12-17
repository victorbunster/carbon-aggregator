"""EPD Australasia: EPD PDFs supplied locally (prototype).

    python -m ingestion run epd-australasia --dir "<folder of EPD PDFs>"
    python -m ingestion run epd-australasia --file EPD.pdf --source-url "<the PDF's URL on epd-australasia.com>"

EPD Australasia's website terms (cl. 2.3.6) prohibit automated scripting, so
this connector never fetches from epd-australasia.com: a maintainer downloads
the PDFs and points the connector at them. Structured ILCD+EPD data from the
International EPD System is the preferred route once API access is granted
(docs/ingestion.md).

Extraction (pdftotext -raw, one text per page):
- EPDs listed in mappings/epd_australasia.json (by registration number, or by
  series for a new version) are read at the recorded locators: page, row
  label and value index, with the page context checked.
- Other EPDs are read heuristically: the first number after "GWP-total" and
  "GWP-GHG" on the first page of results that shows A1-A3. Their material is
  matched by 'material_rules' or left for review.
Values extracted from a PDF always need review before they are published.
"""
import re
from datetime import date
from pathlib import Path

from ..records import Record, UNIT_ALIASES, coefficient, number, uuid7
from ..retrieve import from_file
from ..sources import number_after, pdf_pages_of
from .base import Connector, load_mapping

REG_NO = re.compile(r"\b(EPD-IES-|IES-EPD-|S-P-)(\d{4,})(?::(\d{3}))?")
METHODS = {"GWP-total": "EN 15804+A2 GWP-total, as declared in the EPD",
           "GWP-GHG": "GWP-GHG as declared in the EPD (PCR 2019:14; biogenic CO2 excluded)"}
HEURISTIC_METHODS = {"GWP-total": "EN 15804+A2 GWP-total, as declared in the EPD",
                     "GWP-GHG": "GWP-GHG as declared in the EPD"}
MONTHS = {m: i + 1 for i, m in enumerate(["january", "february", "march", "april", "may", "june", "july", "august",
                                          "september", "october", "november", "december"])}


def date_forms(iso):
    d = date.fromisoformat(iso)
    return {iso, f"{d.day}/{d.month}/{d.year}", f"{d.day:02d}-{d.month:02d}-{d.year}", f"{d.day}.{d.month}.{d.year}",
            f"{d.day:02d}.{d.month:02d}.{d.year}", f"{d.day:02d}/{d.month:02d}/{d.year}"}


def find_date(text, labels):
    """The first date after one of the labels, as ISO 8601 (day-first numeric dates, as used in Australia)."""
    for label in labels:
        at = text.find(label)
        if at < 0:
            continue
        rest = text[at + len(label):][:80]
        if m := re.search(r"(\d{4})-(\d{2})-(\d{2})", rest):
            return f"{m[1]}-{m[2]}-{m[3]}"
        if m := re.search(r"(\d{1,2})[./-](\d{1,2})[./-](\d{4})", rest):
            return date(int(m[3]), int(m[2]), int(m[1])).isoformat()
        if m := re.search(r"(\d{1,2}) ([A-Za-z]+) (\d{4})", rest):
            if m[2].lower() in MONTHS:
                return date(int(m[3]), MONTHS[m[2].lower()], int(m[1])).isoformat()
        if m := re.search(r"([A-Za-z]+) (\d{1,2}),? (\d{4})", rest):
            if m[1].lower() in MONTHS:
                return date(int(m[3]), MONTHS[m[1].lower()], int(m[2])).isoformat()
    return None


def find_version(text):
    m = re.search(r"\bVersion:?\s*(\d+(?:\.\d+)?)\b", text)
    return m.group(1) if m else None


def registration_number(text):
    """The most frequent registration number in the text, normalised to EPD-IES-0000000:000 form."""
    counts = {}
    for prefix, digits, version in REG_NO.findall(text):
        prefix = "EPD-IES-" if prefix in ("EPD-IES-", "IES-EPD-") else prefix
        number_ = prefix + (digits.zfill(7) if prefix == "EPD-IES-" else digits)
        key = (number_, version)
        counts[key] = counts.get(key, 0) + 1
    if not counts:
        return None, None
    best = max(counts, key=lambda k: (counts[k], bool(k[1])))
    versions = [v for (n, v) in counts if n == best[0] and v]
    return best[0], best[1] or (max(versions) if versions else None)


class EPDAustralasia(Connector):
    name = "epd-australasia"
    data_source_id = "epd-australasia"
    description = "EPD Australasia EPD PDFs, supplied locally (prototype; values always reviewed)"

    def add_arguments(self, parser):
        parser.add_argument("--dir", help="a folder of EPD PDFs")
        parser.add_argument("--file", action="append", default=[], help="an EPD PDF (repeatable)")
        parser.add_argument("--source-url", help="the URL of a single --file on epd-australasia.com (for EPDs not in the mapping)")
        parser.set_defaults(url=[])  # never fetched: EPD Australasia terms cl. 2.3.6

    def retrieve(self, args):
        files = [Path(f) for f in args.file]
        if args.dir:
            files += sorted(Path(args.dir).glob("*.pdf"))
        if not files:
            raise ValueError("give --dir or --file")
        return [from_file(f) for f in files]

    def extract(self, item, args, reference):
        mapping = load_mapping("epd_australasia.json")
        pages = pdf_pages_of(item)
        whole = " ".join(pages)
        reg_no, reg_version = registration_number(whole)
        entry, how, external_id, version = None, None, None, None
        for ext_id, e in mapping["epds"].items():
            if e["file_name"] == item.name or (reg_no and reg_version and ext_id == f"{reg_no}:{reg_version}"):
                entry, how, external_id, version = e, "mapped", ext_id, e["document"]["version"]
                break
        if entry is None:
            if not reg_no:
                yield Record.failed(None, item.location, "no EPD registration number found in the text")
                return
            series = [(k, e) for k, e in mapping["epds"].items() if k.split(":")[0] == reg_no]
            if series:
                entry, how = max(series)[1], "series"  # a new version of a mapped EPD
            # International EPD System numbers carry the version as a suffix (EPD-IES-0025330:002);
            # older S-P- numbers do not, so their version comes from the text and needs review
            version = reg_version or find_version(whole) or "?"
            external_id = f"{reg_no}:{reg_version}" if reg_no.startswith("EPD-IES-") and reg_version else reg_no

        doc_attrs = {"file_name": item.name, "file_sha256": item.sha256, "file_bytes": len(item.data),
                     "programme": "The International EPD System, regional programme EPD Australasia"}
        if how == "mapped":
            document = dict(entry["document"], id=uuid7(), url=entry["url"], retrieved_at=item.retrieved_at,
                            source_attributes=dict(doc_attrs, epd_page=entry["epd_page"]))
        else:
            published = find_date(whole, ["Date of publication", "Publication date", "Issue date", "Date of issue"])
            document = {"id": uuid7(), "title": (entry or {}).get("document", {}).get("title") or f"EPD {external_id}",
                        "version": version, "standard": "EN 15804+A2" if "15804" in whole else None,
                        "pcr": "PCR 2019:14 Construction products" if "2019:14" in whole else None,
                        "third_party_verified": "verif" in whole.lower(), "publication_date": published,
                        "valid_from": find_date(whole, ["Registration date", "Valid from"]) or published,
                        "valid_until": find_date(whole, ["Valid until", "Validity date", "Expiry date"]),
                        "url": args.source_url if len(args.file) == 1 and not args.dir else None,
                        "retrieved_at": item.retrieved_at, "source_attributes": dict(doc_attrs),
                        "notes": "Imported by the ingestion framework from the PDF text (heuristic extraction): check every field."}
            if entry:
                document["notes"] += f" New version of {reg_no}; products and locators from the mapping of the earlier version."
        if how == "mapped" and not any(f in whole for f in date_forms(document["valid_until"])):
            yield Record.failed(None, item.location, f"the PDF does not show the recorded valid-until date "
                                                     f"{document['valid_until']}: it may be another version", external_id)
            return

        if entry:
            for product in entry["products"]:
                for indicator, loc in product["values"].items():
                    rec = self._located(item, pages, external_id, version, document, product, indicator, loc, how)
                    if rec.errors and how == "series" and len(entry["products"]) == 1:
                        # a new version may lay its tables out differently: read the row heuristically,
                        # keeping the product and material decided for the earlier version
                        rec = next((r for r in self._heuristic(item, pages, whole, external_id, version, document,
                                                               mapping, product) if r.gwp_indicator == indicator), rec)
                    yield rec
        else:
            yield from self._heuristic(item, pages, whole, external_id, version, document, mapping)

    def _located(self, item, pages, external_id, version, document, product, indicator, loc, how):
        row_id = f'p. {loc["page"]}, row "{loc["row"]}", A1-A3'
        rec = Record(external_id=external_id, version=version, source_record_id=row_id, gwp_indicator=indicator,
                     record_name=product["record_name"], extraction_method=f"pdf-text: {how} locator",
                     requires_review=True, document=document, coefficient={},
                     material_id=product["material_id"], match_method="mapping: epd_australasia.json",
                     product={"id": uuid7(), "name": product["name"], "product_code": product["product_code"],
                              "description": product["description"]},
                     manufacturer={"id": uuid7(), "name": product["manufacturer"], "country_code": "AU"})
        page = pages[loc["page"] - 1] if 0 < loc["page"] <= len(pages) else ""
        if " ".join(loc["context"].split()) not in page:
            rec.errors.append(f"context {loc['context']!r} not on p. {loc['page']}: the layout differs from the mapped version")
            return rec
        value = number_after(page, loc["row"], loc["index"])
        if value is None:
            rec.errors.append(f"no value after {loc['row']!r} on p. {loc['page']}")
            return rec
        attrs = {"pdf_page": loc["page"], "pdf_row": loc["row"], "pdf_value_index": loc["index"], "pdf_context": loc["context"]}
        if "ar5" in loc:
            a = loc["ar5"]
            attrs.update(gwp_ghg_ipcc_ar5_kgco2e=number(number_after(pages[a["page"] - 1], a["row"], a["index"])),
                         ar5_pdf_page=a["page"], ar5_pdf_row=a["row"], ar5_pdf_value_index=a["index"])
        rec.coefficient = coefficient(source_record_name=product["record_name"], geography_code=product["geography_code"],
                                      characterisation_method=METHODS[indicator], data_specificity=product["data_specificity"],
                                      declared_value=value, declared_unit=product["declared_unit"], source_attributes=attrs)
        return rec

    def _heuristic(self, item, pages, whole, external_id, version, document, mapping, mapped=None):
        """Read the first value of each result row. mapped: a product from the mapping (a new version of a mapped EPD)."""
        unit = declared_unit(whole)
        owner = re.search(r"(?:EPD owner|Owner of the EPD|Declaration owner|EPD Owner):?\s*(?:Declaration owner\s*)?"
                          r"([A-Z][\w&.,' -]{2,60}?(?:Pty Ltd|Limited|Ltd|PTY LTD))", whole)
        name = document["title"] if not document["title"].startswith("EPD ") else (pages[0][:120] if pages else item.name)
        material = None
        lowered = (pages[0] if pages else "").lower()
        for rule in mapping["material_rules"]:
            if all(word in lowered for word in rule["all"]) and rule.get("unit") in (None, unit):
                material = rule["material_id"]
                break
        found = False
        for indicator, pattern in RESULT_ROWS.items():
            for i, page in enumerate(pages, 1):
                m = pattern.search(page)
                if not m:
                    continue
                label, value = m.group(1), m.group(2)
                rec = Record(external_id=external_id, version=version, source_record_id=f'p. {i}, row "{label}", first value',
                             gwp_indicator=indicator, record_name=name, extraction_method="pdf-text: heuristic (first value of the row)",
                             requires_review=True, document=document, coefficient={},
                             material_id=material, match_method="rule: epd_australasia.json material_rules" if material else None,
                             product={"id": uuid7(), "name": name, "product_code": None, "description": None} if owner else None,
                             manufacturer={"id": uuid7(), "name": owner.group(1).strip(), "country_code": "AU"} if owner else None)
                geography, specificity = "AU", "product"
                if mapped:
                    name, geography, specificity = mapped["record_name"], mapped["geography_code"], mapped["data_specificity"]
                    rec.record_name, rec.material_id, rec.match_method = name, mapped["material_id"], "mapping: epd_australasia.json (earlier version)"
                    rec.product = {"id": uuid7(), "name": mapped["name"], "product_code": mapped["product_code"],
                                   "description": mapped["description"]}
                    rec.manufacturer = {"id": uuid7(), "name": mapped["manufacturer"], "country_code": "AU"}
                    if unit is not None and unit != mapped["declared_unit"]:
                        rec.errors.append(f"declared unit {unit} differs from the earlier version's {mapped['declared_unit']}")
                if unit is None:
                    rec.errors.append("declared unit not found in the text")
                else:
                    rec.coefficient = coefficient(
                        source_record_name=name, geography_code=geography, characterisation_method=HEURISTIC_METHODS[indicator],
                        data_specificity=specificity, declared_value=value, declared_unit=unit,
                        source_attributes={"pdf_page": i, "pdf_row": label, "pdf_value_index": 0,
                                           "extraction_note": "First value of the first matching result row; "
                                                              "check that it is the A1-A3 total for the declared product."})
                if document["url"] is None:
                    rec.errors.append("no URL for this EPD: run it alone with --file and --source-url, or add it to mappings/epd_australasia.json")
                found = True
                yield rec
                break
        if not found:
            yield Record.failed(None, item.location, "no GWP-total or GWP-GHG result row found", external_id)


# A result row: the indicator (with an optional footnote mark), its unit, then the first value.
_UNIT = r"(?:\s?\d)?\s+kg\s?CO\s?2?\s?-?\s?eq?\.?\s+"
_VALUE = r"(-?\d+(?:\.\d+)?(?:E[+-]\d+)?)"
RESULT_ROWS = {"GWP-total": re.compile(r"(GWP-[Tt]otal)" + _UNIT + _VALUE),
               "GWP-GHG": re.compile(r"(GWP-GHG)" + _UNIT + _VALUE)}
_UNITS = [(re.compile(r"\b1\s?(m3|m³|m2|m²|kg|tonne|t)\b"), None), (re.compile(r"one (?:metric )?tonne"), "t"),
          (re.compile(r"(?:one|1) (?:flat )?square met"), "m2"), (re.compile(r"(?:one|1) cubic met"), "m3"),
          (re.compile(r"(?:one|1) kilogram"), "kg")]


def declared_unit(text):
    """The declared unit stated after the first "declared unit" that is followed by one, normalised."""
    for at in (m.end() for m in re.finditer(r"[Dd]eclared [Uu]nit", text)):
        window = text[at:at + 150]
        hits = [(m.start(), unit or UNIT_ALIASES.get(m.group(1))) for pattern, unit in _UNITS
                for m in [pattern.search(window)] if m]
        if hits:
            return min(hits)[1]
    return None
