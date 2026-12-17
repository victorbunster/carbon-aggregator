"""Offline tests of the ingestion framework: no database, no network.

    python -m unittest discover -s tests/ingestion
"""
import argparse
import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from ingestion import monitor, pipeline, records, retrieve, sources
from ingestion.connectors import CONNECTORS
from ingestion.connectors import epd_australasia, nabers, rebuilt_pcf
from ingestion.records import Ignored, Record
from ingestion.validate import validate

import fixtures

REFERENCE = {
    "materials": {"asphalt": "kg", "concrete-in-situ-up-to-10mpa": "m3", "steel-reinforcing": "kg",
                  "masonry-clay-brick": "kg", "aggregate-quarried-fill": "kg"},
    "indicators": ["GWP-total", "GWP-fossil", "GWP-GHG"],
    "geographies": ["AU", "AU-NSW", "AU-VIC"],
    "modules": ["A1", "A2", "A3", "A4", "A5", "C1", "C2", "C3", "C4", "D"],
}


def item(data, name):
    return retrieve.Retrieved(location=name, data=data, retrieved_at="2027-01-01T00:00:00+00:00", path=None)


def args(**kw):
    base = {"file": [], "url": [], "dir": None, "source_url": None, "version": None, "report": [],
            "latest": False, "mapped": False}
    base.update(kw)
    return argparse.Namespace(**base)


def extract(connector_name, data, name, **kw):
    out = list(CONNECTORS[connector_name]().extract(item(data, name), args(**kw), REFERENCE))
    for r in out:
        if isinstance(r, Record):
            validate(r, REFERENCE)
    return out


class Normalisation(unittest.TestCase):
    def test_per_tonne_to_per_kg(self):
        self.assertEqual(records.normalise(1060, "t"), (1.06, "kg", 0.001, "Declared per tonne; normalised to per kg."))

    def test_declared_quantity_and_tonnes_co2e(self):
        gwp, unit, factor, _ = records.normalise(2.5, "m3", declared_quantity=10, declared_value_unit="tCO2e")
        self.assertEqual((gwp, unit, factor), (250, "m3", 1))

    def test_spreadsheet_float_noise(self):
        self.assertEqual(records.number("2.5299999999999998"), 2.53)
        self.assertEqual(records.number("1,060"), 1060)
        self.assertIsNone(records.number("n/a"))

    def test_unknown_unit(self):
        with self.assertRaises(ValueError):
            records.normalise(1, "litre")

    def test_uuid7(self):
        a, b = records.uuid7(), records.uuid7()
        self.assertRegex(a, r"^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
        self.assertNotEqual(a, b)


class Validation(unittest.TestCase):
    def record(self, **coef):
        c = records.coefficient(source_record_name="x", geography_code="AU", characterisation_method="m",
                                data_specificity="generic", declared_value=10, declared_unit="kg")
        c.update(coef)
        return Record(external_id="X", version="1", source_record_id="row 1", gwp_indicator="GWP-GHG", record_name="x",
                      extraction_method="test", material_id="asphalt", coefficient=c,
                      document={"id": "d", "title": "t", "url": "https://example.org/x", "retrieved_at": "2027-01-01"})

    def test_valid(self):
        self.assertEqual(validate(self.record(), REFERENCE).errors, [])

    def test_unit_must_match_the_material(self):
        r = self.record()
        r.material_id = "concrete-in-situ-up-to-10mpa"
        self.assertIn("does not match the functional unit", " ".join(validate(r, REFERENCE).errors))

    def test_materials_are_never_created(self):
        r = self.record()
        r.material_id = "new-material"
        self.assertIn("never created automatically", " ".join(validate(r, REFERENCE).errors))

    def test_indicator_is_not_converted(self):
        r = self.record()
        r.gwp_indicator = "GWP-luluc"
        self.assertIn("never converted", " ".join(validate(r, REFERENCE).errors))

    def test_gwp_value_must_follow_from_the_declared_value(self):
        self.assertIn("does not follow", " ".join(validate(self.record(gwp_value=11), REFERENCE).errors))

    def test_geography_modules_dates_provenance(self):
        r = self.record(geography_code="NZ", modules=["A9"])
        r.document.update(url="ftp://x", valid_from="2027-01-02", valid_until="2026-01-01")
        text = " ".join(validate(r, REFERENCE).errors)
        for expected in ("geography", "modules", "not an http(s) URL", "before valid_from"):
            self.assertIn(expected, text)


class Nabers(unittest.TestCase):
    def setUp(self):
        self.out = extract("nabers", fixtures.nabers_xlsx(), "nmef.xlsx")
        self.recs = [r for r in self.out if isinstance(r, Record)]

    def test_rows(self):
        self.assertEqual(len(self.recs), 4)
        self.assertEqual(sum(isinstance(r, Ignored) for r in self.out), 1)

    def test_mapped_row_keeps_declared_values(self):
        asphalt = next(r for r in self.recs if r.record_name == "Asphalt: Asphalt")
        self.assertEqual(asphalt.errors, [])
        self.assertEqual((asphalt.material_id, asphalt.gwp_indicator, asphalt.version), ("asphalt", "GWP-GHG", "2099.1"))
        c = asphalt.coefficient
        self.assertEqual((c["declared_value"], c["declared_unit"], c["gwp_value"], c["unit"]), (120.5, "t", 0.1205, "kg"))
        self.assertEqual(asphalt.source_record_id, 'Sheet "Emission Factors database", row 10')
        self.assertEqual(asphalt.document["source_attributes"]["file_sha256"], item(fixtures.nabers_xlsx(), "x").sha256)

    def test_unknown_category_goes_to_review(self):
        mystery = next(r for r in self.recs if r.record_name.startswith("Mystery"))
        self.assertIsNone(mystery.material_id)
        self.assertEqual(mystery.errors, [])

    def test_bad_row_does_not_stop_the_import(self):
        bad = next(r for r in self.recs if "litre" in " ".join(r.errors))
        self.assertTrue(bad.errors)
        self.assertEqual(sum(not r.errors for r in self.recs), 3)

    def test_layout_change_is_detected(self):
        data = fixtures.make_xlsx({"Introduction": {"C13": "x"}, "Emission Factors database": {"H9": "Average"}})
        with self.assertRaisesRegex(ValueError, "layout has changed"):
            extract("nabers", data, "x.xlsx")


class AusLCI(unittest.TestCase):
    def test_three_methods_per_process(self):
        out = extract("auslci", fixtures.auslci_xlsx(), "AusLCI_CF_V99_Construction.xlsx")
        recs = [r for r in out if isinstance(r, Record)]
        self.assertEqual(sum(isinstance(r, Ignored) for r in out), 1)  # the electricity process
        asphalt = {r.gwp_indicator: r for r in recs if r.material_id == "asphalt"}
        self.assertEqual(set(asphalt), {"GWP-GHG", "GWP-total", "GWP-fossil"})
        self.assertEqual(asphalt["GWP-fossil"].coefficient["declared_value"], 0.05)
        self.assertEqual(asphalt["GWP-GHG"].coefficient["source_attributes"]["land_use_change_kgco2e"], 3.24e-05)
        self.assertEqual(asphalt["GWP-GHG"].version, "V99")
        novel = [r for r in recs if r.record_name.startswith("Concrete, novel")]
        self.assertEqual(len(novel), 3)
        self.assertTrue(all(r.material_id is None for r in novel))


class EPDs(unittest.TestCase):
    def test_registration_numbers(self):
        self.assertEqual(epd_australasia.registration_number("IES-EPD-25330:002 and EPD-IES-0025330:002"), ("EPD-IES-0025330", "002"))
        self.assertEqual(epd_australasia.registration_number("S-P-00999 S-P-00999"), ("S-P-00999", None))

    def test_dates_and_units(self):
        self.assertEqual(epd_australasia.find_date("Valid until 28/02/2032", ["Valid until"]), "2032-02-28")
        self.assertEqual(epd_australasia.find_date("Valid until 1 March 2030", ["Valid until"]), "2030-03-01")
        self.assertEqual(epd_australasia.declared_unit("declared unit of one metric tonne of product"), "t")
        self.assertEqual(epd_australasia.declared_unit("Declared Unit one flat square metre (1 m2) of steel"), "m2")

    def test_new_version_of_a_mapped_epd(self):
        with mock.patch.object(epd_australasia, "pdf_pages_of", return_value=fixtures.EPD_PAGES):
            recs = extract("epd-australasia", b"%PDF", "rebar-003.pdf")
        self.assertEqual(len(recs), 2)
        for r in recs:
            self.assertEqual((r.external_id, r.version, r.material_id), ("EPD-IES-0025330:003", "003", "steel-reinforcing"))
            self.assertTrue(r.requires_review)
            self.assertEqual(r.document["valid_until"], "2032-02-28")
        values = {r.gwp_indicator: r.coefficient["declared_value"] for r in recs}
        self.assertEqual(values, {"GWP-total": 1050, "GWP-GHG": 1040})
        self.assertEqual(recs[0].coefficient["gwp_value"], 1.05)

    def test_unknown_epd_is_heuristic_and_needs_a_url(self):
        pages = [p.replace("0025330", "0099999") for p in fixtures.EPD_PAGES]
        with mock.patch.object(epd_australasia, "pdf_pages_of", return_value=pages):
            recs = extract("epd-australasia", b"%PDF", "unknown.pdf")
        self.assertEqual({r.extraction_method for r in recs}, {"pdf-text: heuristic (first value of the row)"})
        self.assertEqual({r.coefficient["declared_value"] for r in recs}, {1050, 1040})
        self.assertTrue(all("no URL" in " ".join(r.errors) for r in recs))
        self.assertEqual(recs[0].manufacturer["name"], "InfraBuild Australia Pty Ltd")


class PCFs(unittest.TestCase):
    def test_unmapped_report(self):
        with mock.patch.object(rebuilt_pcf, "pdf_pages_of", return_value=fixtures.PCF_PAGES):
            (r,) = extract("rebuilt-pcf", b"%PDF", "0f0f0f0f-0000-4000-8000-000000000000.pdf")
        self.assertEqual(r.errors, [])
        self.assertEqual((r.gwp_indicator, r.version, r.material_id), ("GWP-fossil", "2027-03-02", "masonry-clay-brick"))
        self.assertEqual((r.coefficient["declared_value"], r.coefficient["gwp_value"]), (250.5, 0.2505))
        self.assertEqual(r.coefficient["source_attributes"]["stage_rows_a1_a2_a3_kgco2e"]["Luluc"], ["< 0.01", "0.00", "< 0.01"])
        self.assertEqual(r.document["valid_until"], "2032-03-02")
        self.assertEqual(r.manufacturer["name"], "EXAMPLE BRICKS PTY LTD")
        self.assertTrue(r.requires_review)

    def test_excluded_report_is_ignored(self):
        with mock.patch.object(rebuilt_pcf, "pdf_pages_of", return_value=fixtures.PCF_PAGES):
            out = extract("rebuilt-pcf", b"%PDF", "1f37110a-bb30-4a1e-8669-ffed546eeda8.pdf")
        self.assertIsInstance(out[0], Ignored)

    def test_report_ids_only(self):
        with self.assertRaisesRegex(ValueError, "not a Rebuilt report id"):
            CONNECTORS["rebuilt-pcf"]().retrieve(args(report=["../../etc"]))


class Custom(unittest.TestCase):
    def test_entries(self):
        good = {"external_id": "CA-1", "version": "1", "title": "Maintainer estimate", "url": "https://example.org/basis",
                "source_record_id": "entry asphalt", "gwp_indicator": "GWP-GHG", "material_id": "asphalt",
                "geography_code": "AU", "characterisation_method": "Estimate", "data_specificity": "generic",
                "declared_value": 0.1, "declared_unit": "kg"}
        data = json.dumps({"coefficients": [good, {"external_id": "CA-2"}]}).encode()
        recs = extract("custom", data, "coefficients.json")
        self.assertEqual(recs[0].errors, [])
        self.assertTrue(recs[0].requires_review)
        self.assertIn("missing", recs[1].errors[0])

    def test_repository_file_parses(self):
        path = Path(__file__).resolve().parents[2] / "ingestion" / "custom" / "coefficients.json"
        self.assertIsInstance(json.loads(path.read_text(encoding="utf-8"))["coefficients"], list)


class Pipeline(unittest.TestCase):
    def run_batch(self, files, known=frozenset(), force=False):
        with tempfile.TemporaryDirectory() as tmp:
            paths = []
            for name, data in files:
                p = Path(tmp) / name
                p.write_bytes(data)
                paths.append(str(p))
            return pipeline.build_batch(CONNECTORS["nabers"](), args(file=paths), REFERENCE, known, force)

    def test_one_bad_file_does_not_stop_the_run(self):
        batch = self.run_batch([("broken.xlsx", b"not a zip"), ("good.xlsx", fixtures.nabers_xlsx())])
        failed = [r for r in batch["records"] if r["errors"] and r["external_id"] == "?"]
        self.assertEqual(len(failed), 1)
        self.assertEqual(sum(1 for r in batch["records"] if r["external_id"] == "NABERS-NMEF"), 4)
        self.assertEqual(batch["ignored"], 1)
        self.assertEqual(len(batch["files"]), 2)

    def test_known_file_is_skipped_unless_forced(self):
        data = fixtures.nabers_xlsx()
        sha = item(data, "x").sha256
        self.assertEqual(self.run_batch([("a.xlsx", data)], known={sha})["records"], [])
        self.assertTrue(self.run_batch([("a.xlsx", data)], known={sha})["files"][0]["unchanged"])
        self.assertEqual(len(self.run_batch([("a.xlsx", data)], known={sha}, force=True)["records"]), 4)

    def test_duplicate_keys_in_a_run_are_flagged(self):
        data = fixtures.nabers_xlsx()
        batch = self.run_batch([("a.xlsx", data), ("b.xlsx", data)])
        self.assertEqual(sum("duplicate" in " ".join(r["errors"]) for r in batch["records"]), 3)

    def test_batch_is_json(self):
        json.dumps(self.run_batch([("a.xlsx", fixtures.nabers_xlsx())]))


class Retrieval(unittest.TestCase):
    def test_client_identifies_itself(self):
        self.assertIn("github.com/victorbunster/carbon-aggregator", retrieve.USER_AGENT)

    def test_robots_txt_is_honoured(self):
        class Resp:
            def __init__(self, body): self.body = body
            def read(self): return self.body
            def __enter__(self): return self
            def __exit__(self, *a): return False
        robots = b"User-agent: *\nDisallow: /private/\n"
        retrieve._robots.clear()
        with mock.patch.object(retrieve.urllib.request, "urlopen", return_value=Resp(robots)), \
             mock.patch.object(retrieve, "MIN_INTERVAL", 0):
            self.assertFalse(retrieve._robots_allows("https://example.org/private/file.xlsx"))
            self.assertTrue(retrieve._robots_allows("https://example.org/public/file.xlsx"))
            with self.assertRaises(PermissionError):
                retrieve.from_url("https://example.org/private/file.xlsx")

    def test_only_http(self):
        with self.assertRaises(ValueError):
            retrieve.from_url("file:///etc/passwd")


class Scheduled(unittest.TestCase):
    PAGE = """<a href="/sites/default/files/2026-04/National%20material%20emission%20factors%20database%20-%20v2026.1.xlsx">v1</a>
        <a href='/sites/default/files/2026-10/National%20material%20emission%20factors%20database%20-%20v2026.3.xlsx'>v3</a>
        <a href="/sites/default/files/guide.xlsx">guide</a><a href="/report.pdf">pdf</a>"""

    def test_nabers_latest_picks_the_newest_release(self):
        url = nabers.latest_release_link(self.PAGE, nabers.PUBLICATION_PAGE)
        self.assertEqual(url, "https://www.nabers.gov.au/sites/default/files/2026-10/"
                              "National%20material%20emission%20factors%20database%20-%20v2026.3.xlsx")

    def test_nabers_latest_fails_loudly_when_the_page_changes(self):
        with self.assertRaises(ValueError):
            nabers.latest_release_link("<p>moved</p>", nabers.PUBLICATION_PAGE)

    def test_nabers_latest_fetches_the_page_then_the_file(self):
        fetched = []
        def fake(url):
            fetched.append(url)
            data = self.PAGE.encode() if url == nabers.PUBLICATION_PAGE else b"xlsx"
            return retrieve.Retrieved(location=url, data=data, retrieved_at="2027-01-01T00:00:00+00:00", path=None)
        with mock.patch.object(nabers, "from_url", side_effect=fake), mock.patch.object(retrieve, "from_url", side_effect=fake):
            items = nabers.Nabers().retrieve(args(latest=True))
        self.assertEqual(fetched[0], nabers.PUBLICATION_PAGE)
        self.assertEqual(len(items), 1)
        self.assertTrue(items[0].location.endswith("v2026.3.xlsx"))

    def test_rebuilt_mapped_fetches_only_curated_reports(self):
        fetched = []
        def fake(url):
            fetched.append(url)
            return retrieve.Retrieved(location=url, data=b"%PDF", retrieved_at="2027-01-01T00:00:00+00:00", path=None)
        mapping = json.loads((Path(__file__).resolve().parents[2] / "ingestion/mappings/rebuilt_pcf.json").read_text(encoding="utf-8"))
        with mock.patch.object(rebuilt_pcf, "from_url", side_effect=fake):
            rebuilt_pcf.RebuiltPCF().retrieve(args(mapped=True))
        self.assertEqual(fetched, [mapping["report_url"].format(id=r) for r in mapping["reports"]])

    def test_monitor_report_markdown(self):
        rep = {"generated_at": "2027-01-04T20:17:00+00:00", "expiry_window_days": 90,
               "failed_runs": [{"run_id": 7, "data_source_id": "nabers-nmef", "started_at": "2027-01-04T20:17:05", "error": "HTTP 503 | retry"}],
               "pending_reviews": [{"run_id": 8, "data_source_id": "rebuilt", "started_at": "2027-01-04T20:18:00",
                                    "counts": {"new": 1, "changed": 0, "requires_review": 1}, "unmatched": 0}],
               "documents_expiring": [{"external_id": "S-P-1", "version": "1", "data_source_id": "epd-australasia",
                                       "valid_until": "2026-12-01", "state": "expired", "days_left": -34, "active_datasets": 2}],
               "import_status": [{"data_source_id": "rebuilt", "active_datasets": 10, "last_successful_run_at": None,
                                  "last_approved_at": None, "last_failed_at": None}],
               "quality_counts": {"outlier": 1}}
        text = monitor.markdown(rep)
        self.assertEqual(monitor.alerts(rep), 3)
        self.assertIn("**3 items need attention**: 1 failed import, 1 import awaiting review, 1 expired document still in use", text)
        self.assertIn("| #7 | nabers-nmef | 2027-01-04 20:17 | HTTP 503 \\| retry |", text)
        self.assertIn("| S-P-1 1 | epd-australasia | 2026-12-01 | expired | -34 | 2 |", text)
        quiet = dict(rep, failed_runs=[], pending_reviews=[], documents_expiring=[])
        self.assertEqual(monitor.alerts(quiet), 0)
        self.assertIn("Nothing needs attention.", monitor.markdown(quiet))


class Readers(unittest.TestCase):
    def test_xlsx(self):
        cells = sources.read_xlsx(fixtures.make_xlsx({"S": {"A1": "text", "B2": 1.5}}))["S"]
        self.assertEqual(cells, {"A1": "text", "B2": "1.5"})

    def test_number_after(self):
        page = "GWP-total kg CO2-eq. 1.93E+02 5.30E+00"
        self.assertEqual(sources.number_after(page, "GWP-total kg", 0), "1.93E+02")
        self.assertEqual(sources.number_after(page, "GWP-total kg", 1), "5.30E+00")


if __name__ == "__main__":
    unittest.main()
