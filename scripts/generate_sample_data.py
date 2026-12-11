"""Generate the registry's reference data and illustrative sample data.

This script is the single source of truth for:
  schema/reference_data.sql          lookup values (source types, geographies, modules, indicators)
  sample_data/seed.sql               sample materials, products, sources and 20 coefficients
  sample_data/sample_registry.json   the same sample data as JSON
  sample_data/coefficients_flat.csv  the 20 coefficients flattened, one row each

Edit the definitions below, then run:
    python scripts/generate_sample_data.py

Do not edit the generated files by hand. CI regenerates them and fails if they differ.
"""
import csv
import json
import sys
from decimal import Decimal as D
from pathlib import Path

ROOT = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1]

# ---------------------------------------------------------------- reference
source_type = [
    dict(code="EPD", name="Environmental Product Declaration", priority_rank=1,
         description="Verified product declaration to ISO 14025 and EN 15804 / ISO 21930, e.g. registered with EPD Australasia."),
    dict(code="PCF", name="Product Carbon Footprint", priority_rank=2,
         description="Product carbon footprint to ISO 14067 or the GHG Protocol Product Standard; verification varies."),
    dict(code="NABERS", name="NABERS embodied emissions data", priority_rank=3,
         description="Australian material emission factors published by NABERS for embodied emissions assessment."),
    dict(code="AUSLCI", name="AusLCI", priority_rank=4,
         description="Australian national life cycle inventory database, maintained by ALCAS."),
    dict(code="CUSTOM", name="Custom fallback data", priority_rank=5,
         description="Values curated by the registry maintainers where no EPD, PCF, NABERS or AusLCI value exists, e.g. from published literature. Fallback only; each value must record its basis."),
]

geography = [
    dict(code="GLO", name="Global", parent_code=None, is_australian=False),
    dict(code="RoW", name="Rest of World", parent_code=None, is_australian=False),
    dict(code="AU", name="Australia", parent_code=None, is_australian=True),
] + [
    dict(code=f"AU-{c}", name=n, parent_code="AU", is_australian=True)
    for c, n in [("ACT", "Australian Capital Territory"), ("NSW", "New South Wales"),
                 ("NT", "Northern Territory"), ("QLD", "Queensland"), ("SA", "South Australia"),
                 ("TAS", "Tasmania"), ("VIC", "Victoria"), ("WA", "Western Australia")]
]

lifecycle_module = [
    dict(code=c, stage=s, name=n, sort_order=i + 1)
    for i, (c, s, n) in enumerate([
        ("A1", "Product", "Raw material supply"),
        ("A2", "Product", "Transport to manufacturer"),
        ("A3", "Product", "Manufacturing"),
        ("A4", "Construction", "Transport to site"),
        ("A5", "Construction", "Construction and installation"),
        ("B1", "Use", "Use"),
        ("B2", "Use", "Maintenance"),
        ("B3", "Use", "Repair"),
        ("B4", "Use", "Replacement"),
        ("B5", "Use", "Refurbishment"),
        ("B6", "Use", "Operational energy use"),
        ("B7", "Use", "Operational water use"),
        ("C1", "End of life", "Deconstruction and demolition"),
        ("C2", "End of life", "Transport to waste processing"),
        ("C3", "End of life", "Waste processing"),
        ("C4", "End of life", "Disposal"),
        ("D", "Beyond system boundary", "Reuse, recovery and recycling potential"),
    ])
]

gwp_indicator = [
    dict(code="GWP-total", name="Global warming potential, total", includes_biogenic=True,
         description="EN 15804+A2: sum of GWP-fossil, GWP-biogenic and GWP-luluc."),
    dict(code="GWP-fossil", name="Global warming potential, fossil", includes_biogenic=False,
         description="EN 15804+A2: fossil fuel and other fossil sources only."),
    dict(code="GWP-biogenic", name="Global warming potential, biogenic", includes_biogenic=True,
         description="EN 15804+A2: biogenic carbon uptake and release only."),
    dict(code="GWP-luluc", name="Global warming potential, land use and land use change", includes_biogenic=False,
         description="EN 15804+A2: land use and land use change only."),
    dict(code="GWP-GHG", name="Global warming potential, GHG (biogenic CO2 excluded)", includes_biogenic=False,
         description="IPCC GWP100 with biogenic CO2 characterised as zero. Typical of PCFs and LCI database results."),
    dict(code="GWP", name="Global warming potential (EN 15804+A1)", includes_biogenic=None,
         description="Single indicator of EN 15804+A1 EPDs; biogenic carbon treatment depends on the PCR."),
]

# ---------------------------------------------------------------- materials
material_category = [
    dict(id="concrete", parent_id=None, name="Concrete", description=None),
    dict(id="concrete.ready-mix", parent_id="concrete", name="Ready-mix concrete", description=None),
    dict(id="binders", parent_id=None, name="Cement and binders", description=None),
    dict(id="binders.cement", parent_id="binders", name="Cement", description=None),
    dict(id="metals", parent_id=None, name="Metals", description=None),
    dict(id="metals.steel", parent_id="metals", name="Steel", description=None),
    dict(id="metals.aluminium", parent_id="metals", name="Aluminium", description=None),
    dict(id="masonry", parent_id=None, name="Masonry", description=None),
    dict(id="masonry.clay", parent_id="masonry", name="Clay masonry", description=None),
    dict(id="masonry.concrete", parent_id="masonry", name="Concrete masonry", description=None),
    dict(id="linings", parent_id=None, name="Linings and boards", description=None),
    dict(id="linings.plasterboard", parent_id="linings", name="Plasterboard", description=None),
    dict(id="glass", parent_id=None, name="Glass", description=None),
    dict(id="insulation", parent_id=None, name="Insulation", description=None),
    dict(id="insulation.mineral-wool", parent_id="insulation", name="Mineral wool", description=None),
    dict(id="timber", parent_id=None, name="Timber", description=None),
    dict(id="timber.sawn", parent_id="timber", name="Sawn timber", description=None),
    dict(id="timber.engineered", parent_id="timber", name="Engineered timber", description=None),
    dict(id="pavements", parent_id=None, name="Pavements", description=None),
    dict(id="pavements.asphalt", parent_id="pavements", name="Asphalt", description=None),
]


def mat(id, name, cat, unit, desc):
    return dict(id=id, name=name, category_id=cat, functional_unit=unit, description=desc)


material = [
    mat("concrete-ready-mix-32mpa", "Ready-mix concrete, 32 MPa", "concrete.ready-mix", "m3",
        "Normal-class ready-mix concrete, 32 MPa characteristic strength, any binder."),
    mat("concrete-ready-mix-40mpa", "Ready-mix concrete, 40 MPa", "concrete.ready-mix", "m3",
        "Normal-class ready-mix concrete, 40 MPa characteristic strength, any binder."),
    mat("cement-general-purpose", "General purpose cement (Type GP)", "binders.cement", "kg",
        "Portland cement to AS 3972 Type GP."),
    mat("steel-reinforcing-bar", "Steel reinforcing bar", "metals.steel", "kg",
        "Deformed reinforcing bar to AS/NZS 4671, e.g. D500N."),
    mat("steel-hot-rolled-section", "Structural steel, hot-rolled section", "metals.steel", "kg",
        "Hot-rolled structural sections (UB, UC, PFC, angles) to AS/NZS 3679.1."),
    mat("steel-sheet-coated-painted", "Steel sheet, metallic-coated and pre-painted", "metals.steel", "kg",
        "Zinc-aluminium coated, pre-painted steel sheet for roofing and cladding."),
    mat("aluminium-extrusion", "Aluminium extrusion", "metals.aluminium", "kg",
        "Extruded aluminium profile, mill finish, for windows, facades and framing."),
    mat("brick-clay-fired", "Clay brick, fired", "masonry.clay", "kg",
        "Extruded or pressed fired clay brick."),
    mat("block-concrete-masonry", "Concrete masonry block", "masonry.concrete", "kg",
        "Hollow dense-weight concrete masonry unit."),
    mat("plasterboard-10mm", "Plasterboard, 10 mm standard", "linings.plasterboard", "m2",
        "Standard gypsum plasterboard, 10 mm thick."),
    mat("glass-float-clear", "Float glass, clear", "glass", "kg",
        "Clear annealed float glass, unprocessed."),
    mat("insulation-glasswool-batt-r2-5", "Glasswool batt, R2.5", "insulation.mineral-wool", "m2",
        "Glasswool wall batt with thermal resistance R2.5 (approx. 90 mm)."),
    mat("timber-softwood-sawn-kd", "Sawn softwood, kiln-dried", "timber.sawn", "m3",
        "Kiln-dried sawn plantation softwood, e.g. MGP10 radiata pine."),
    mat("timber-glulam", "Glued laminated timber (glulam)", "timber.engineered", "m3",
        "Glued laminated timber to AS/NZS 1328."),
    mat("asphalt-dense-graded", "Asphalt, dense graded", "pavements.asphalt", "kg",
        "Hot-mix dense-graded asphalt, e.g. AC14."),
]

FICTIONAL = "Fictional manufacturer used in the illustrative sample dataset."
manufacturer = [
    dict(id="mfr-example-readymix", name="Example Readymix Pty Ltd", abn=None, country_code="AU", website=None),
    dict(id="mfr-example-cement", name="Example Cement Pty Ltd", abn=None, country_code="AU", website=None),
    dict(id="mfr-example-reo", name="Example Reinforcing Pty Ltd", abn=None, country_code="AU", website=None),
    dict(id="mfr-example-steel", name="Example Steel Co Pty Ltd", abn=None, country_code="AU", website=None),
    dict(id="mfr-example-clay", name="Example Clay Products Pty Ltd", abn=None, country_code="AU", website=None),
    dict(id="mfr-example-gypsum", name="Example Gypsum Pty Ltd", abn=None, country_code="AU", website=None),
    dict(id="mfr-example-insulation", name="Example Insulation Pty Ltd", abn=None, country_code="AU", website=None),
    dict(id="mfr-example-timber", name="Example Engineered Timber Pty Ltd", abn=None, country_code="AU", website=None),
]


def prd(id, mat_id, mfr, name, code, desc=None):
    return dict(id=id, material_id=mat_id, manufacturer_id=mfr, name=name, product_code=code, description=desc)


product = [
    prd("prd-readymix-n32-std", "concrete-ready-mix-32mpa", "mfr-example-readymix", "N32 standard mix", "N32-20-100"),
    prd("prd-readymix-n32-lc", "concrete-ready-mix-32mpa", "mfr-example-readymix", "N32 low-carbon mix (40% SCM)", "N32-20-100-LC40",
        "32 MPa mix with 40% of cement replaced by fly ash and slag."),
    prd("prd-readymix-n40-std", "concrete-ready-mix-40mpa", "mfr-example-readymix", "N40 standard mix", "N40-20-80"),
    prd("prd-cement-gp", "cement-general-purpose", "mfr-example-cement", "GP cement, bulk", "GP-BULK"),
    prd("prd-reo-d500n", "steel-reinforcing-bar", "mfr-example-reo", "D500N reinforcing bar (EAF route)", "D500N"),
    prd("prd-steel-hot-rolled", "steel-hot-rolled-section", "mfr-example-steel", "Hot-rolled structural sections", "HRS-300"),
    prd("prd-steel-sheet-042", "steel-sheet-coated-painted", "mfr-example-steel", "Pre-painted Zn-Al coated sheet, 0.42 mm BMT", "PP-ZA-042"),
    prd("prd-brick-std", "brick-clay-fired", "mfr-example-clay", "Standard extruded brick 230x110x76", "STD-76"),
    prd("prd-plasterboard-10", "plasterboard-10mm", "mfr-example-gypsum", "Standard plasterboard 10 mm", "SPB-10"),
    prd("prd-glasswool-r25", "insulation-glasswool-batt-r2-5", "mfr-example-insulation", "Glasswool wall batt R2.5", "GW-WB-R25"),
    prd("prd-glulam-gl18", "timber-glulam", "mfr-example-timber", "GL18 glulam, radiata pine", "GL18"),
]

# ---------------------------------------------------------------- sources
data_source = [
    dict(id="epd-australasia", source_type="EPD", name="EPD Australasia", publisher="EPD Australasia Ltd",
         url="https://epd-australasia.com", licence="Set by each EPD owner; documents are publicly accessible",
         redistribution="unknown", notes=None),
    dict(id="pcf-example-steel", source_type="PCF", name="Example Steel Co product carbon footprints",
         publisher="Example Steel Co Pty Ltd", url=None, licence=None, redistribution="unknown",
         notes=FICTIONAL),
    dict(id="pcf-example-insulation", source_type="PCF", name="Example Insulation product carbon footprints",
         publisher="Example Insulation Pty Ltd", url=None, licence=None, redistribution="unknown",
         notes=FICTIONAL),
    dict(id="nabers", source_type="NABERS", name="NABERS embodied emissions materials data",
         publisher="NABERS (NSW Government)", url="https://www.nabers.gov.au", licence=None,
         redistribution="unknown", notes=None),
    dict(id="auslci", source_type="AUSLCI", name="AusLCI", publisher="Australian Life Cycle Assessment Society (ALCAS)",
         url="https://www.auslci.com.au", licence=None, redistribution="unknown", notes=None),
    dict(id="custom", source_type="CUSTOM", name="Carbon Aggregator custom fallback factors",
         publisher="Carbon Aggregator maintainers", url="https://github.com/victorbunster/carbon-aggregator",
         licence="CC BY 4.0 (registry's own curation); cited sources keep their own terms",
         redistribution="allowed",
         notes="Curated by the registry. Each coefficient records the basis of its value in source_attributes."),
]

ILLUS = "ILLUSTRATIVE SAMPLE: not a real published document. Values are indicative only."
RETRIEVED = "2026-12-01T00:00:00+00:00"
A2 = "EN 15804:2012+A2:2019"
A1 = "EN 15804:2012+A1:2013"
PCR = "PCR 2019:14 Construction products"


def doc(id, src, ext, title, version, standard, pcr, verified, pub, vf, vu, attrs=None):
    return dict(id=id, data_source_id=src, external_id=ext, title=title, version=version, standard=standard,
                pcr=pcr, third_party_verified=verified, publication_date=pub, valid_from=vf, valid_until=vu,
                url=f"https://example.org/registry-sample/{ext}", retrieved_at=RETRIEVED,
                source_attributes=attrs or {}, notes=ILLUS)


source_document = [
    doc("doc-epd-0001", "epd-australasia", "EPD-EXAMPLE-0001", "EPD: Example Readymix concrete, Victorian plants",
        "1.1", A2, PCR + " + c-PCR-003 Concrete", True, "2024-03-15", "2024-03-15", "2029-03-14",
        {"plants": ["Example Plant A", "Example Plant B"], "programme_operator": "EPD Australasia"}),
    doc("doc-epd-0002", "epd-australasia", "EPD-EXAMPLE-0002", "EPD: Example Readymix concrete, NSW plants",
        "1.0", A2, PCR + " + c-PCR-003 Concrete", True, "2025-06-02", "2025-06-02", "2030-06-01"),
    doc("doc-epd-0003", "epd-australasia", "EPD-EXAMPLE-0003", "EPD: Example Cement GP cement",
        "2.0", A2, PCR + " + c-PCR-001 Cement", True, "2023-11-20", "2023-11-20", "2028-11-19"),
    doc("doc-epd-0004", "epd-australasia", "EPD-EXAMPLE-0004", "EPD: Example Reinforcing D500N bar",
        "1.0", A2, PCR, True, "2025-02-10", "2025-02-10", "2030-02-09",
        {"production_route": "EAF", "recycled_content_pct": 95}),
    doc("doc-epd-0005", "epd-australasia", "EPD-EXAMPLE-0005", "EPD: Example Steel hot-rolled structural sections",
        "1.0", A1, "PCR 2012:01 Construction products and services v2.3", True, "2022-02-28", "2022-02-28", "2027-02-27",
        {"production_route": "BF-BOF"}),
    doc("doc-epd-0006", "epd-australasia", "EPD-EXAMPLE-0006", "EPD: Example Clay Products extruded bricks",
        "1.0", A2, PCR, True, "2021-07-01", "2021-07-01", "2026-06-30"),
    doc("doc-epd-0007", "epd-australasia", "EPD-EXAMPLE-0007", "EPD: Example Gypsum plasterboard range",
        "1.2", A2, PCR, True, "2024-09-30", "2024-09-30", "2029-09-29"),
    doc("doc-epd-0008", "epd-australasia", "EPD-EXAMPLE-0008", "EPD: Example Engineered Timber glulam",
        "1.0", A2, PCR + " + c-PCR-006 Wood", True, "2025-04-14", "2025-04-14", "2030-04-13",
        {"biogenic_carbon_content_kgC_per_m3": 225}),
    doc("doc-pcf-0001", "pcf-example-steel", "PCF-EXAMPLE-0001", "PCF: Pre-painted Zn-Al coated steel sheet",
        "2025", "ISO 14067:2018", None, False, "2025-08-01", "2025-08-01", "2027-07-31"),
    doc("doc-pcf-0002", "pcf-example-insulation", "PCF-EXAMPLE-0002", "PCF: Glasswool wall batts",
        "1.0", "ISO 14067:2018", None, True, "2026-01-20", "2026-01-20", "2029-01-19",
        {"verifier": "Example Assurance Pty Ltd"}),
    doc("doc-nabers-2025", "nabers", "NABERS-EE-MATERIALS-EXAMPLE", "NABERS embodied emissions materials data",
        "2025.1", A2, None, None, "2025-07-01", "2025-07-01", None),
    doc("doc-auslci-1-42", "auslci", "AUSLCI-EXAMPLE", "AusLCI database release",
        "1.42", "ISO 14044:2006", None, None, "2024-05-01", "2024-05-01", None),
    doc("doc-custom-2026-1", "custom", "CUSTOM-FALLBACK", "Custom fallback factors",
        "2026.1", None, None, False, "2026-11-01", "2026-11-01", None,
        {"review": "Maintainer-reviewed, not third-party verified"}),
]

# ---------------------------------------------------------------- coefficients
A1A3 = ["A1", "A2", "A3"]
EF31 = "EF 3.1 (EN 15804+A2)"
CML = "CML-IA baseline (EN 15804+A1)"
AR5 = "IPCC AR5 GWP100"
AR6 = "IPCC AR6 GWP100"


def coef(n, mat_id, prod, docid, rec, recname, geo, ind, method, spec, dv, dq, du, unit, factor=D(1),
         dvu="kgCO2e", note=None, attrs=None, boundary="cradle-to-gate", modules=A1A3):
    dv, dq, factor = D(str(dv)), D(str(dq)), D(str(factor))
    mult = D(1000) if dvu == "tCO2e" else D(1)
    gwp = (dv * mult / dq * factor).quantize(D("0.000001")).normalize()
    return dict(id=f"coef-{n:04d}", material_id=mat_id, product_id=prod, source_document_id=docid,
                source_record_id=rec, source_record_name=recname, source_url=None,
                geography_code=geo, gwp_indicator=ind, characterisation_method=method,
                system_boundary=boundary, data_specificity=spec,
                declared_value=dv, declared_value_unit=dvu, declared_quantity=dq, declared_unit=du,
                gwp_value=gwp, unit=unit, normalisation_factor=factor, normalisation_note=note,
                status="active", source_attributes=attrs or {}, modules=modules)


T2KG = D("0.001")
carbon_coefficient = [
    coef(1, "concrete-ready-mix-32mpa", "prd-readymix-n32-std", "doc-epd-0001", "Table 5, mix N32-20-100",
         "N32-20-100", "AU-VIC", "GWP-total", EF31, "product", 339, 1, "m3", "m3",
         attrs={"slump_mm": 100, "max_aggregate_mm": 20}),
    coef(2, "concrete-ready-mix-32mpa", "prd-readymix-n32-lc", "doc-epd-0001", "Table 5, mix N32-20-100-LC40",
         "N32-20-100-LC40", "AU-VIC", "GWP-total", EF31, "product", 241, 1, "m3", "m3",
         attrs={"scm_pct": 40}),
    coef(3, "concrete-ready-mix-32mpa", None, "doc-nabers-2025", "NABERS-EX-0012",
         "Concrete, 32 MPa, Australian average", "AU", "GWP-total", EF31, "industry-average", 364, 1, "m3", "m3"),
    coef(4, "concrete-ready-mix-40mpa", "prd-readymix-n40-std", "doc-epd-0002", "Table 6, mix N40-20-80",
         "N40-20-80", "AU-NSW", "GWP-total", EF31, "product", 398, 1, "m3", "m3"),
    coef(5, "cement-general-purpose", "prd-cement-gp", "doc-epd-0003", "Table 4, GP cement",
         "General Purpose cement", "AU", "GWP-total", EF31, "product", 862, 1, "t", "kg", T2KG,
         note="Declared per tonne; divided by 1,000."),
    coef(6, "cement-general-purpose", None, "doc-custom-2026-1", "custom-0001",
         "Portland cement, international generic", "RoW", "GWP-total", EF31, "generic", "0.914", 1, "kg", "kg",
         attrs={"basis": "Illustrative international literature average",
                "fallback_reason": "Illustrates the fallback case; an Australian EPD exists (coef-0005)."}),
    coef(7, "steel-reinforcing-bar", "prd-reo-d500n", "doc-epd-0004", "Table 3, D500N bar",
         "D500N reinforcing bar", "AU", "GWP-total", EF31, "product", "1.24", 1, "t", "kg", T2KG,
         dvu="tCO2e", note="Declared as tCO2e per tonne; x1,000 then divided by 1,000."),
    coef(8, "steel-reinforcing-bar", None, "doc-auslci-1-42", "auslci-example-0101",
         "Reinforcing steel, at plant/AU", "AU", "GWP-GHG", AR5, "industry-average", "1.52", 1, "kg", "kg"),
    coef(9, "steel-hot-rolled-section", "prd-steel-hot-rolled", "doc-epd-0005", "Table 8, average of sections",
         "Hot-rolled structural sections", "AU", "GWP", CML, "manufacturer-average", "2.63", 1, "t", "kg", T2KG,
         dvu="tCO2e", note="Declared as tCO2e per tonne."),
    coef(10, "steel-sheet-coated-painted", "prd-steel-sheet-042", "doc-pcf-0001", "Section 4.2",
         "Pre-painted Zn-Al coated sheet 0.42 BMT", "AU", "GWP-GHG", AR6, "product", 2980, 1, "t", "kg", T2KG,
         note="Declared per tonne."),
    coef(11, "aluminium-extrusion", None, "doc-nabers-2025", "NABERS-EX-0031",
         "Aluminium extrusion, Australian average", "AU", "GWP-total", EF31, "industry-average", "14.8", 1, "kg", "kg"),
    coef(12, "aluminium-extrusion", None, "doc-custom-2026-1", "custom-0002",
         "Aluminium extrusion, global generic", "GLO", "GWP-total", EF31, "generic", "10.9", 1, "kg", "kg",
         attrs={"basis": "Illustrative global literature average",
                "fallback_reason": "Illustrates the fallback case; Australian data exists (coef-0011)."}),
    coef(13, "brick-clay-fired", "prd-brick-std", "doc-epd-0006", "Table 4, per brick",
         "Standard extruded brick 230x110x76", "AU-VIC", "GWP-total", EF31, "product", "0.77", 1, "piece", "kg",
         D(1) / D("3.5"), note="Declared per brick; brick mass 3.5 kg from EPD product description."),
    coef(14, "block-concrete-masonry", None, "doc-auslci-1-42", "auslci-example-0144",
         "Concrete block, at plant/AU", "AU", "GWP-GHG", AR5, "industry-average", "0.118", 1, "kg", "kg"),
    coef(15, "plasterboard-10mm", "prd-plasterboard-10", "doc-epd-0007", "Table 6, 10 mm standard",
         "Standard plasterboard 10 mm", "AU", "GWP-total", EF31, "product", "2.36", 1, "m2", "m2"),
    coef(16, "glass-float-clear", None, "doc-nabers-2025", "NABERS-EX-0047",
         "Float glass, clear", "AU", "GWP-total", EF31, "industry-average", "1.36", 1, "kg", "kg"),
    coef(17, "insulation-glasswool-batt-r2-5", "prd-glasswool-r25", "doc-pcf-0002", "Table 2, R2.5 wall batt",
         "Glasswool wall batt R2.5 90 mm", "AU", "GWP-GHG", AR6, "product", "1.52", 1, "m2", "m2",
         attrs={"thickness_mm": 90, "r_value": 2.5}),
    coef(18, "timber-softwood-sawn-kd", None, "doc-auslci-1-42", "auslci-example-0210",
         "Sawn softwood, kiln dried, at mill/AU", "AU", "GWP-GHG", AR5, "industry-average", 128, 1, "m3", "m3",
         attrs={"moisture_content_pct": 12}),
    coef(19, "timber-glulam", "prd-glulam-gl18", "doc-epd-0008", "Table 7, GL18",
         "GL18 glulam", "AU", "GWP-total", EF31, "product", -598, 1, "m3", "m3",
         note="Negative: includes biogenic carbon stored in the timber (released again in C3/C4)."),
    coef(20, "asphalt-dense-graded", None, "doc-auslci-1-42", "auslci-example-0302",
         "Asphalt, dense graded, at plant/AU", "AU", "GWP-GHG", AR5, "industry-average", 52, 1, "t", "kg", T2KG,
         note="Declared per tonne."),
]

# ---------------------------------------------------------------- writers
ORDER = [("source_type", source_type), ("geography", geography), ("lifecycle_module", lifecycle_module),
         ("gwp_indicator", gwp_indicator)]
SAMPLE = [("material_category", material_category), ("material", material), ("manufacturer", manufacturer),
          ("product", product), ("data_source", data_source), ("source_document", source_document)]


def lit(v):
    if v is None:
        return "NULL"
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, D)):
        return str(v)
    if isinstance(v, dict):
        return "'" + json.dumps(v).replace("'", "''") + "'::jsonb"
    return "'" + str(v).replace("'", "''") + "'"


def inserts(table, rows):
    cols = list(rows[0].keys())
    lines = [f"INSERT INTO {table} ({', '.join(cols)}) VALUES"]
    vals = ["    (" + ", ".join(lit(r[c]) for c in cols) + ")" for r in rows]
    return "\n".join(lines) + "\n" + ",\n".join(vals) + ";\n"


coef_rows = [{k: v for k, v in c.items() if k != "modules"} for c in carbon_coefficient]
module_rows = [dict(coefficient_id=c["id"], module_code=m) for c in carbon_coefficient for m in c["modules"]]

hdr = ("-- Generated by scripts/generate_sample_data.py. Do not edit by hand.\n"
       "-- Load after schema/schema.sql.\n\nBEGIN;\n\n")
(ROOT / "schema" / "reference_data.sql").write_text(
    hdr + "\n".join(inserts(t, r) for t, r in ORDER) + "\nCOMMIT;\n", encoding="utf-8", newline="\n")

sample_hdr = ("-- ILLUSTRATIVE SAMPLE DATA. Manufacturers, products, document identifiers and URLs\n"
              "-- are fictional; GWP values are indicative of typical Australian magnitudes only.\n"
              "-- Do not use for design or reporting. Load after schema.sql and reference_data.sql.\n"
              "-- Generated by scripts/generate_sample_data.py. Do not edit by hand.\n\nBEGIN;\n\n")
(ROOT / "sample_data" / "seed.sql").write_text(
    sample_hdr + "\n".join(inserts(t, r) for t, r in SAMPLE + [("carbon_coefficient", coef_rows),
                                                              ("carbon_coefficient_module", module_rows)])
    + "\nCOMMIT;\n", encoding="utf-8", newline="\n")


def jsonable(o):
    if isinstance(o, D):
        return float(o) if o != o.to_integral_value() else int(o)
    raise TypeError(o)


registry = {"_notice": ILLUS}
for t, r in SAMPLE:
    registry[t] = r
registry["carbon_coefficient"] = carbon_coefficient  # modules embedded as a list
(ROOT / "sample_data" / "sample_registry.json").write_text(
    json.dumps(registry, indent=2, default=jsonable, ensure_ascii=False) + "\n", encoding="utf-8", newline="\n")

# flat CSV, same shape as the v_coefficient view
mats = {m["id"]: m for m in material}
prods = {p["id"]: p for p in product}
mfrs = {m["id"]: m for m in manufacturer}
docs = {d["id"]: d for d in source_document}
srcs = {s["id"]: s for s in data_source}
geos = {g["code"]: g for g in geography}
with open(ROOT / "sample_data" / "coefficients_flat.csv", "w", newline="", encoding="utf-8") as f:
    w = csv.writer(f, lineterminator="\n")
    w.writerow(["coefficient_id", "material_id", "material_name", "product_name", "manufacturer_name",
                "gwp_value", "gwp_unit", "declared_value", "declared_value_unit", "declared_quantity",
                "declared_unit", "gwp_indicator", "characterisation_method", "standard", "modules",
                "geography", "is_australian", "data_specificity", "source_type", "source_identifier",
                "source_record_id", "dataset_version", "publication_date", "valid_from", "valid_until",
                "source_url"])
    for c in carbon_coefficient:
        p = prods.get(c["product_id"])
        d = docs[c["source_document_id"]]
        s = srcs[d["data_source_id"]]
        w.writerow([c["id"], c["material_id"], mats[c["material_id"]]["name"], p["name"] if p else "",
                    mfrs[p["manufacturer_id"]]["name"] if p else "", c["gwp_value"], "kgCO2e/" + c["unit"],
                    c["declared_value"], c["declared_value_unit"], c["declared_quantity"], c["declared_unit"],
                    c["gwp_indicator"], c["characterisation_method"], d["standard"],
                    f"{c['modules'][0]}-{c['modules'][-1]}", c["geography_code"],
                    geos[c["geography_code"]]["is_australian"], c["data_specificity"], s["source_type"],
                    d["external_id"], c["source_record_id"], d["version"], d["publication_date"],
                    d["valid_from"], d["valid_until"] or "", d["url"]])

print("coefficients:", len(carbon_coefficient), "materials:", len(material))
