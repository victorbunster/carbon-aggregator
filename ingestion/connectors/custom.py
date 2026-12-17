"""Custom fallback: maintainer-curated coefficients from a JSON file in the repository.

    python -m ingestion run custom --file ingestion/custom/coefficients.json

For values with no better source, entered by hand under the registry's own
data source (carbon-aggregator, source type CUSTOM). Each entry names its
document and coefficient explicitly; nothing is inferred. The file format is
described in ingestion/custom/README.md.
"""
import json

from ..records import Record, coefficient, uuid7
from .base import Connector

REQUIRED = ("external_id", "version", "title", "url", "source_record_id", "gwp_indicator", "material_id",
            "geography_code", "characterisation_method", "data_specificity", "declared_value", "declared_unit")


class Custom(Connector):
    name = "custom"
    data_source_id = "carbon-aggregator"
    description = "Maintainer-curated coefficients (JSON file in the repository)"

    def add_arguments(self, parser):
        parser.add_argument("--file", action="append", default=[], required=True, help="a JSON file of custom coefficients")
        parser.set_defaults(url=[])

    def extract(self, item, args, reference):
        entries = json.loads(item.data.decode("utf-8"))["coefficients"]
        documents = {}
        for i, e in enumerate(entries, 1):
            missing = [k for k in REQUIRED if e.get(k) in (None, "")]
            key = (e.get("external_id"), e.get("version"))
            document = documents.setdefault(key, {
                "id": uuid7(), "title": e.get("title"), "version": e.get("version"),
                "publication_date": e.get("publication_date"), "valid_from": e.get("valid_from"),
                "valid_until": e.get("valid_until"), "url": e.get("url"), "retrieved_at": item.retrieved_at,
                "source_attributes": {"file_name": item.name, "file_sha256": item.sha256}, "notes": e.get("document_notes")})
            rec = Record(external_id=e.get("external_id") or "?", version=e.get("version") or "?",
                         source_record_id=e.get("source_record_id") or f"entry {i}", gwp_indicator=e.get("gwp_indicator") or "?",
                         record_name=e.get("name") or e.get("source_record_id"), extraction_method="manual entry",
                         requires_review=True, document=document, coefficient={},
                         material_id=e.get("material_id"), match_method="stated in the file")
            if missing:
                rec.errors.append(f"entry {i}: missing {', '.join(missing)}")
            else:
                try:
                    rec.coefficient = coefficient(
                        source_record_name=e.get("name"), geography_code=e["geography_code"],
                        characterisation_method=e["characterisation_method"], data_specificity=e["data_specificity"],
                        declared_value=e["declared_value"], declared_unit=e["declared_unit"],
                        declared_quantity=e.get("declared_quantity", 1),
                        declared_value_unit=e.get("declared_value_unit", "kgCO2e"), modules=e.get("modules"),
                        system_boundary=e.get("system_boundary", "cradle-to-gate"), source_url=e.get("source_url"),
                        source_attributes=e.get("source_attributes"))
                except (ValueError, ArithmeticError) as err:
                    rec.errors.append(f"entry {i}: {err}")
            yield rec
