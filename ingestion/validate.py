"""Validation of a staged record before it is staged.

The database checks the same rules again when the run is classified and when
it is published (constraints on the published tables).
"""
from datetime import date
from decimal import Decimal

GWP_INDICATORS_LABEL_ONLY = "never converted between GWP variants"
REQUIRED_DOCUMENT = ("id", "title", "url", "retrieved_at")
SYSTEM_BOUNDARIES = {"cradle-to-gate", "cradle-to-gate-with-options", "cradle-to-grave", "cradle-to-cradle"}
SPECIFICITY = {"product", "manufacturer-average", "industry-average", "generic"}


def _date(value):
    return date.fromisoformat(value) if value else None


def validate(record, reference):
    """Append problems to record.errors. reference: materials {id: functional unit}, indicators,
    geographies, modules (from the database, see reference_data())."""
    e = record.errors
    c, d = record.coefficient, record.document
    if not c:
        if not e:
            e.append("no coefficient was extracted")
        return record  # extraction failed: its errors say why; the field checks would only repeat them
    for key in ("external_id", "version", "source_record_id"):
        if not str(getattr(record, key) or "").strip() or getattr(record, key) == "?":
            e.append(f"missing {key}")
    if record.gwp_indicator not in reference["indicators"]:
        e.append(f"GWP indicator {record.gwp_indicator!r} is not a registry indicator (label it as published; {GWP_INDICATORS_LABEL_ONLY})")
    for key in REQUIRED_DOCUMENT:
        if not d.get(key):
            e.append(f"document has no {key} (provenance is required)")
    if d.get("url") and not str(d["url"]).startswith(("https://", "http://")):
        e.append(f"document url {d['url']!r} is not an http(s) URL")
    try:
        start, end, published = _date(d.get("valid_from")), _date(d.get("valid_until")), _date(d.get("publication_date"))
        if start and end and end < start:
            e.append(f"valid_until {end} is before valid_from {start}")
        if published and end and end < published:
            e.append(f"valid_until {end} is before the publication date {published}")
    except ValueError as err:
        e.append(f"invalid date: {err}")
    if c.get("geography_code") not in reference["geographies"]:
        e.append(f"geography {c.get('geography_code')!r} is not a registry geography")
    modules = c.get("modules") or []
    if not modules or any(m not in reference["modules"] for m in modules):
        e.append(f"life-cycle modules {modules} are not valid registry modules")
    if c.get("system_boundary") not in SYSTEM_BOUNDARIES:
        e.append(f"system boundary {c.get('system_boundary')!r} is not recognised")
    if c.get("data_specificity") not in SPECIFICITY:
        e.append(f"data specificity {c.get('data_specificity')!r} is not recognised")
    if c.get("declared_value") is None:
        e.append("declared value is missing or not a number")
    if not c.get("characterisation_method"):
        e.append("characterisation method is missing")
    if c.get("declared_value") is not None and c.get("gwp_value") is not None:
        expected = (Decimal(str(c["declared_value"])) * (1000 if c.get("declared_value_unit") == "tCO2e" else 1)
                    / Decimal(str(c["declared_quantity"])) * Decimal(str(c["normalisation_factor"])))
        if abs(expected - Decimal(str(c["gwp_value"]))) > abs(expected) * Decimal("1e-6") + Decimal("1e-12"):
            e.append(f"gwp_value {c['gwp_value']} does not follow from the declared value ({expected})")
    if record.material_id is not None:
        unit = reference["materials"].get(record.material_id)
        if unit is None:
            e.append(f"material {record.material_id!r} is not in the registry (materials are never created automatically)")
        elif unit != c.get("unit"):
            e.append(f"unit {c.get('unit')!r} does not match the functional unit {unit!r} of {record.material_id}")
    if record.product and not record.manufacturer:
        e.append("a product needs its manufacturer")
    return record


def reference_data():
    """Reference data from the database, for validation."""
    from . import db
    return db.query("""
        SELECT jsonb_build_object(
            'materials', (SELECT jsonb_object_agg(id, functional_unit) FROM public.material),
            'indicators', (SELECT jsonb_agg(code) FROM public.gwp_indicator),
            'geographies', (SELECT jsonb_agg(code) FROM public.geography),
            'modules', (SELECT jsonb_agg(code) FROM public.lifecycle_module))""")
