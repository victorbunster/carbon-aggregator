"""Integration tests of staging and publication against a throwaway database.

The database must be built from supabase/migrations and supabase/real_data.sql,
and the tests change it (runs are committed), so never point them at a
database you want to keep. They run only when INGESTION_DB_TESTS=1:

    INGESTION_DB_TESTS=1 DATABASE_URL=postgresql://.../ingestion_check python -m unittest discover -s tests/ingestion

Covered: staging, the review queue, approval with reviewer and time recorded,
re-import without duplicates, a changed value (a new coefficient superseding
the old one), a new document version that
supersedes the old one (never deleting it), the review gate for PDF values,
atomic publication, dry runs and refused data sources.
"""
import argparse
import os
import tempfile
import unittest
from datetime import date
from pathlib import Path

from ingestion import db, pipeline
from ingestion.connectors import CONNECTORS

import fixtures

ENABLED = os.environ.get("INGESTION_DB_TESTS") == "1"


def serial(iso):
    return (date.fromisoformat(iso) - date(1899, 12, 30)).days


def scalar(sql):
    return db.query(f"SELECT to_jsonb(({sql}))")


@unittest.skipUnless(ENABLED, "set INGESTION_DB_TESTS=1 and a throwaway DATABASE_URL to run")
class Publication(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def nabers(self, name, data, dry_run=False, force=False):
        path = Path(self.tmp.name) / name
        path.write_bytes(data)
        args = argparse.Namespace(file=[str(path)], url=[], source_url=None)
        return pipeline.run(CONNECTORS["nabers"](), args, dry_run=dry_run, force=force)

    def coefficients(self, version):
        return scalar(f"""SELECT jsonb_object_agg(c.source_record_name, jsonb_build_object('status', c.status, 'gwp', c.gwp_value))
                          FROM carbon_coefficient c JOIN source_document d ON d.id = c.source_document_id
                          WHERE d.data_source_id = 'nabers-nmef' AND d.version = '{version}'""") or {}

    def test_full_cycle(self):
        total = lambda: scalar("SELECT count(*) FROM carbon_coefficient")  # noqa: E731
        runs = lambda: scalar("SELECT count(*) FROM ingestion.import_run")  # noqa: E731
        start_total, published_2026 = total(), len(self.coefficients("2026.3"))
        self.assertEqual(published_2026, 46)

        # a dry run stages nothing
        before = runs()
        self.nabers("v1.xlsx", fixtures.nabers_xlsx("2099.1", serial("2099-01-01")), dry_run=True)
        self.assertEqual(runs(), before)

        # 1. stage version 2099.1: 2 new, 1 for the review queue, 1 rejected, 1 ignored
        s = self.nabers("v1.xlsx", fixtures.nabers_xlsx("2099.1", serial("2099-01-01")))
        run1, counts = s["run"]["id"], s["run"]["counts"]
        self.assertEqual((s["run"]["outcome"], counts["new"], counts["unmatched"], counts["rejected"], counts["ignored"]),
                         ("staged", 2, 1, 1, 1))
        self.assertEqual(total(), start_total)  # nothing is published by staging

        # the queued record gets a material, then the run is approved
        queued = next(r for r in s["records"] if r["change"] == "unmatched")
        with self.assertRaises(db.DatabaseError):
            db.query(f"SELECT ingestion.set_material({queued['id']}, 'no-such-material', 'Test Reviewer')")
        db.query(f"SELECT ingestion.set_material({queued['id']}, 'aggregate-quarried-fill', 'Test Reviewer')")
        s = db.query(f"SELECT ingestion.approve({run1}, 'Test Reviewer', 'first import')")
        self.assertEqual((s["run"]["outcome"], s["run"]["reviewed_by"]), ("approved", "Test Reviewer"))
        self.assertIsNotNone(s["run"]["reviewed_at"])
        self.assertEqual((s["run"]["counts"]["published"], s["run"]["counts"]["superseded"]), (3, published_2026))
        v1 = self.coefficients("2099.1")
        self.assertEqual({k: v["status"] for k, v in v1.items()},
                         {"Asphalt: Asphalt": "active", "Concrete in-situ: ≤10 MPa": "active", "Mystery: Unknown material": "active"})
        self.assertEqual(v1["Asphalt: Asphalt"]["gwp"], 0.1205)
        # the earlier release is superseded, never deleted
        self.assertEqual({v["status"] for v in self.coefficients("2026.3").values()}, {"superseded"})
        self.assertEqual(total(), start_total + 3)
        with self.assertRaises(db.DatabaseError):  # an approved run cannot be approved again
            db.query(f"SELECT ingestion.approve({run1}, 'Test Reviewer')")

        # 2. the same file again: recognised by its hash, nothing staged
        s = self.nabers("v1.xlsx", fixtures.nabers_xlsx("2099.1", serial("2099-01-01")))
        self.assertEqual((s["run"]["outcome"], s["run"]["counts"]["files_unchanged"], s["run"]["counts"]["records"]),
                         ("no_changes", 1, 0))
        # forced re-extraction: every published record is unchanged, so no duplicates
        s = self.nabers("v1.xlsx", fixtures.nabers_xlsx("2099.1", serial("2099-01-01")), force=True)
        self.assertEqual((s["run"]["counts"]["unchanged"], s["run"]["counts"]["new"]), (2, 0))
        db.query(f"SELECT ingestion.approve({s['run']['id']}, 'Test Reviewer')")
        self.assertEqual(total(), start_total + 3)

        # 3. a corrected value in the same version: a new coefficient supersedes the
        #    published one, which is kept unchanged (corrections never overwrite)
        rows = [("Asphalt", "Asphalt", "tonne", 121.0), ("Concrete in-situ", "≤10 MPa", "m³", 300)]
        s = self.nabers("v1b.xlsx", fixtures.nabers_xlsx("2099.1", serial("2099-01-01"), rows))
        changed = [r for r in s["records"] if r["change"] == "changed"]
        self.assertEqual(len(changed), 1)
        self.assertEqual(set(changed[0]["changed_fields"]), {"declared_value", "gwp_value"})
        old_id = changed[0]["published_coefficient_id"]
        s = db.query(f"SELECT ingestion.approve({s['run']['id']}, 'Test Reviewer')")
        self.assertEqual(s["run"]["counts"]["corrected"], 1)
        old = scalar(f"SELECT jsonb_build_object('status', status, 'gwp', gwp_value, 'by', superseded_by) "
                     f"FROM carbon_coefficient WHERE id = '{old_id}'")
        new = scalar(f"SELECT jsonb_build_object('status', status, 'gwp', gwp_value) FROM carbon_coefficient "
                     f"WHERE id = '{old['by']}'")
        self.assertEqual((old["status"], old["gwp"], new["status"], new["gwp"]), ("superseded", 0.1205, "active", 0.121))
        self.assertEqual(scalar(f"SELECT string_agg(action, ',' ORDER BY id) FROM admin.change_log "
                                f"WHERE entity_type = 'coefficient' AND entity_id IN ('{old_id}', '{old['by']}') "
                                f"AND action <> 'imported'"), "superseded,corrected (re-import)")
        self.assertEqual(total(), start_total + 4)

        # 4. a new version is a new document; publishing it supersedes the earlier version
        s = self.nabers("v2.xlsx", fixtures.nabers_xlsx("2099.2", serial("2099-06-01"), rows))
        self.assertEqual(s["run"]["counts"]["new"], 2)
        s = db.query(f"SELECT ingestion.approve({s['run']['id']}, 'Test Reviewer')")
        self.assertEqual((s["run"]["counts"]["documents_added"], s["run"]["counts"]["superseded"]), (1, 3))
        self.assertEqual({v["status"] for v in self.coefficients("2099.1").values()}, {"superseded"})
        self.assertEqual({v["status"] for v in self.coefficients("2099.2").values()}, {"active"})
        self.assertEqual(total(), start_total + 6)
        self.assertEqual(scalar("SELECT count(*) FROM source_document WHERE external_id = 'NABERS-NMEF'"), 3)

        # 5. a rejected run publishes nothing and records who closed it
        s = self.nabers("v3.xlsx", fixtures.nabers_xlsx("2099.3", serial("2099-09-01"), rows))
        s = db.query(f"SELECT ingestion.reject({s['run']['id']}, 'Test Reviewer', 'test')")
        self.assertEqual((s["run"]["outcome"], s["run"]["reviewed_by"]), ("rejected", "Test Reviewer"))
        self.assertEqual(total(), start_total + 6)

    def test_review_gate_and_atomic_publication(self):
        import json
        entry = {"external_id": "CA-TEST", "version": "1", "title": "Test estimate", "url": "https://example.org/basis",
                 "source_record_id": "entry 1", "gwp_indicator": "GWP-GHG", "material_id": "asphalt", "name": "Test asphalt",
                 "geography_code": "AU", "characterisation_method": "Estimate", "data_specificity": "generic",
                 "declared_value": 0.1, "declared_unit": "kg"}
        path = Path(self.tmp.name) / "custom.json"
        second = dict(entry, source_record_id="entry 2", name="Test asphalt 2")
        path.write_text(json.dumps({"coefficients": [entry, second]}), encoding="utf-8")
        s = pipeline.run(CONNECTORS["custom"](), argparse.Namespace(file=[str(path)], url=[]))
        run = s["run"]["id"]
        self.assertEqual(s["run"]["counts"]["requires_review"], 2)
        with self.assertRaisesRegex(db.DatabaseError, "need review"):
            db.query(f"SELECT ingestion.approve({run}, 'Test Reviewer')")

        # a failure during publication (the second record breaks a table constraint) rolls the whole run back
        before = scalar("SELECT count(*) FROM carbon_coefficient")
        db.query("UPDATE ingestion.staged_record SET coefficient = coefficient || '{\"gwp_value\": 999}' "
                 f"WHERE run_id = {run} AND source_record_id = 'entry 2'")
        with self.assertRaisesRegex(db.DatabaseError, "ck_coefficient_normalisation"):
            db.query(f"SELECT ingestion.approve({run}, 'Test Reviewer', NULL, true)")
        self.assertEqual(scalar("SELECT count(*) FROM carbon_coefficient"), before)
        self.assertEqual(scalar("SELECT count(*) FROM source_document WHERE external_id = 'CA-TEST'"), 0)
        self.assertEqual(scalar(f"SELECT outcome FROM ingestion.import_run WHERE id = {run}"), "staged")

        # once reviewed (and fixed), it publishes
        db.query("UPDATE ingestion.staged_record SET coefficient = coefficient || '{\"gwp_value\": 0.1}' "
                 f"WHERE run_id = {run} AND source_record_id = 'entry 2'")
        s = db.query(f"SELECT ingestion.approve({run}, 'Test Reviewer', 'values checked', true)")
        self.assertEqual(s["run"]["counts"]["published"], 2)
        self.assertEqual(scalar("SELECT count(*) FROM carbon_coefficient c JOIN source_document d ON d.id = c.source_document_id "
                                "WHERE d.external_id = 'CA-TEST' AND d.data_source_id = 'carbon-aggregator'"), 2)

    def test_version_suffix_series(self):
        import json
        base = {"title": "Series test", "url": "https://example.org/series", "source_record_id": "entry 1",
                "gwp_indicator": "GWP-GHG", "material_id": "asphalt", "name": "Series asphalt", "geography_code": "AU",
                "characterisation_method": "Estimate", "data_specificity": "generic", "declared_unit": "kg"}
        statuses = {}
        for version, value, published in (("001", 0.1, "2027-01-01"), ("002", 0.2, "2027-06-01")):
            path = Path(self.tmp.name) / f"series-{version}.json"
            entry = dict(base, external_id=f"CA-SERIES:{version}", version=version, declared_value=value,
                         publication_date=published)
            path.write_text(json.dumps({"coefficients": [entry]}), encoding="utf-8")
            s = pipeline.run(CONNECTORS["custom"](), argparse.Namespace(file=[str(path)], url=[]))
            s = db.query(f"SELECT ingestion.approve({s['run']['id']}, 'Test Reviewer', NULL, true)")
            statuses[version] = s["run"]["counts"]["superseded"]
        self.assertEqual(statuses, {"001": 0, "002": 1})
        self.assertEqual(scalar("SELECT jsonb_object_agg(d.external_id, c.status) FROM carbon_coefficient c "
                                "JOIN source_document d ON d.id = c.source_document_id WHERE d.external_id LIKE 'CA-SERIES:%'"),
                         {"CA-SERIES:001": "superseded", "CA-SERIES:002": "active"})

    def test_refused_sources(self):
        with self.assertRaisesRegex(db.DatabaseError, "not in the registry"):
            db.query("SELECT ingestion.stage('{\"data_source_id\": \"no-such-source\", \"connector\": \"x\", \"connector_version\": \"1\"}')")
        db.query("UPDATE data_source SET redistribution = 'restricted' WHERE id = 'auslci'")
        try:
            with self.assertRaisesRegex(db.DatabaseError, "not allowed"):
                db.query("SELECT ingestion.stage('{\"data_source_id\": \"auslci\", \"connector\": \"x\", \"connector_version\": \"1\"}')")
        finally:
            db.query("UPDATE data_source SET redistribution = 'allowed' WHERE id = 'auslci'")


if __name__ == "__main__":
    unittest.main()
