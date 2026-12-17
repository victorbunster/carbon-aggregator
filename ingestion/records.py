"""Staged records: one coefficient with its document, product and manufacturer."""
import os
import time
from dataclasses import dataclass, field
from decimal import Decimal

# Declared units as sources write them, and how each normalises to a material's functional unit.
UNIT_ALIASES = {"m³": "m3", "m3": "m3", "m²": "m2", "m2": "m2", "kg": "kg", "t": "t", "tonne": "t", "tonnes": "t"}
NORMALISATION = {("kg", "kg"): (Decimal(1), None), ("t", "kg"): (Decimal("0.001"), "Declared per tonne; normalised to per kg."),
                 ("m3", "m3"): (Decimal(1), None), ("m2", "m2"): (Decimal(1), None)}
TARGET_UNIT = {"kg": "kg", "t": "kg", "m3": "m3", "m2": "m2"}
A1_A3 = ["A1", "A2", "A3"]


def uuid7():
    """A UUIDv7 string (time-ordered), the registry's id format; uuid.uuid7 needs Python 3.14."""
    ms = time.time_ns() // 1_000_000
    rand = int.from_bytes(os.urandom(10), "big")
    value = (ms & ((1 << 48) - 1)) << 80 | 0x7 << 76 | (rand >> 68 & 0xFFF) << 64 | 0b10 << 62 | rand & ((1 << 62) - 1)
    h = f"{value:032x}"
    return f"{h[:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:]}"


def number(value):
    """A source value as a JSON number (int when whole), or None if it is not a number."""
    if value is None:
        return None
    try:
        f = float(str(value).replace(",", "").strip())  # shortest form: 2.5299999999999998 -> 2.53
    except ValueError:
        return None
    if f != f or f in (float("inf"), float("-inf")):
        return None
    return int(f) if f.is_integer() and abs(f) < 1e15 else f


def normalise(declared_value, declared_unit, declared_quantity=1, declared_value_unit="kgCO2e"):
    """(gwp_value, unit, normalisation_factor, note) by the registry's rule:
    gwp_value = declared_value x (1000 if tCO2e) / declared_quantity x normalisation_factor."""
    unit = TARGET_UNIT.get(declared_unit)
    if unit is None:
        raise ValueError(f"declared unit {declared_unit!r} cannot be normalised to kg, m3 or m2")
    factor, note = NORMALISATION[(declared_unit, unit)]
    value = Decimal(repr(float(declared_value))) * (1000 if declared_value_unit == "tCO2e" else 1)
    gwp = value / Decimal(str(declared_quantity)) * factor
    return number(gwp), unit, number(factor), note


@dataclass
class Ignored:
    """A source row deliberately not imported (named in the connector's mapping)."""
    reason: str


@dataclass
class Record:
    external_id: str
    version: str
    source_record_id: str
    gwp_indicator: str
    record_name: str
    extraction_method: str
    document: dict
    coefficient: dict
    material_id: str | None = None
    match_method: str | None = None
    requires_review: bool = False
    product: dict | None = None
    manufacturer: dict | None = None
    errors: list = field(default_factory=list)
    file_key: str | None = None

    @classmethod
    def failed(cls, file_key, location, error, external_id="?"):
        """A placeholder so a file that could not be extracted shows in the run summary."""
        return cls(external_id=external_id, version="?", source_record_id=f"file {location}", gwp_indicator="?",
                   record_name=location, extraction_method="none", document={}, coefficient={},
                   errors=[f"extraction failed: {error}"], file_key=file_key)

    def key(self):
        return (self.external_id, self.version, self.source_record_id, self.gwp_indicator)

    def to_json(self):
        coefficient = dict(self.coefficient, material_id=self.material_id)
        product = dict(self.product, material_id=self.material_id) if self.product else None
        return {"file_key": self.file_key, "external_id": self.external_id, "version": self.version,
                "source_record_id": self.source_record_id, "gwp_indicator": self.gwp_indicator,
                "record_name": self.record_name, "material_id": self.material_id, "match_method": self.match_method,
                "extraction_method": self.extraction_method, "requires_review": self.requires_review,
                "document": self.document, "coefficient": coefficient, "product": product,
                "manufacturer": self.manufacturer, "errors": self.errors}


def coefficient(*, source_record_name, geography_code, characterisation_method, data_specificity, declared_value,
                declared_unit, declared_quantity=1, declared_value_unit="kgCO2e", modules=None, source_url=None,
                system_boundary="cradle-to-gate", source_attributes=None):
    """A coefficient payload with its normalised value computed by the registry's rule."""
    gwp, unit, factor, note = normalise(declared_value, declared_unit, declared_quantity, declared_value_unit)
    return {"id": uuid7(), "source_record_name": source_record_name, "source_url": source_url,
            "geography_code": geography_code, "characterisation_method": characterisation_method,
            "system_boundary": system_boundary, "data_specificity": data_specificity,
            "declared_value": number(declared_value), "declared_value_unit": declared_value_unit,
            "declared_quantity": number(declared_quantity), "declared_unit": declared_unit,
            "gwp_value": gwp, "unit": unit, "normalisation_factor": factor, "normalisation_note": note,
            "source_attributes": source_attributes or {}, "modules": list(modules or A1_A3)}
