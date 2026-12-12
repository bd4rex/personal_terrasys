from __future__ import annotations

import asyncio
import hashlib
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
import zipfile
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from threading import Barrier, Event
from datetime import datetime
from io import BytesIO
from pathlib import Path
from unittest.mock import MagicMock, patch

from fastapi.testclient import TestClient
from PIL import Image


PROJECT_ROOT = Path(__file__).resolve().parents[1]
API_ROOT = PROJECT_ROOT / "services" / "api"
sys.path.insert(0, str(API_ROOT))


class TransactionPool:
    """A transaction boundary fixture, with no database or SQL execution."""

    def __init__(self, fail_on: int | None = None) -> None:
        self.committed: list[str] = []
        self.transactions = 0
        self.attempts = 0
        self.fail_on = fail_on

    @contextmanager
    def connection(self):
        self.transactions += 1
        pending: list[str] = []
        pool = self

        class Connection:
            def execute(self, sql, params):
                pool.attempts += 1
                if pool.attempts == pool.fail_on:
                    raise RuntimeError("simulated database failure")
                pending.append(params[1])

                class Result:
                    def fetchone(self):
                        return {"id": params[0]}

                return Result()

        yield Connection()
        self.committed.extend(pending)


class IsolatedApiModule(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.directory.cleanup)
        root = Path(cls.directory.name)
        environment = {"DATABASE_URL": "postgresql://unused:unused@127.0.0.1:1/unused"}
        for name in ("MEDIA_ROOT", "EXPORT_ROOT", "TERRAIN_CACHE_ROOT", "MAINTENANCE_ROOT", "MAP_PACK_ROOT", "OSM_ROOT"):
            environment[name] = str(root / name.lower())
        module_name = "terrasys_backend_reliability_test_app"
        spec = importlib.util.spec_from_file_location(module_name, API_ROOT / "app" / "main.py")
        cls.api = importlib.util.module_from_spec(spec)
        sys.modules[module_name] = cls.api
        cls.addClassCleanup(sys.modules.pop, module_name, None)
        # Patch before module import: no real ConnectionPool is ever constructed.
        with patch.dict(os.environ, environment), patch("psycopg_pool.ConnectionPool"):
            spec.loader.exec_module(cls.api)


class IsolatedApiTests(IsolatedApiModule):
    def setUp(self) -> None:
        self.pool = TransactionPool()
        self.pool_patch = patch.object(self.api, "pool", self.pool)
        self.pool_patch.start()
        self.addCleanup(self.pool_patch.stop)
        # Do not enter the lifespan: it warms production catalogs in a background thread.
        self.client = TestClient(self.api.app, raise_server_exceptions=False)
        self.addCleanup(self.client.close)

    @staticmethod
    def gpx(second_latitude: str = "32", second_name: str = "second") -> bytes:
        return (
            '<gpx xmlns="http://www.topografix.com/GPX/1/1">'
            '<trk><name>first</name><trkseg><trkpt lon="118" lat="32"/>'
            '<trkpt lon="118.005" lat="32"/></trkseg></trk>'
            f'<trk><name>{second_name}</name><trkseg><trkpt lon="118" lat="{second_latitude}"/>'
            '<trkpt lon="118.005" lat="32"/></trkseg></trk></gpx>'
        ).encode()

    def import_gpx(self, content: bytes):
        return self.client.post("/imports/gpx", files={"file": ("tracks.gpx", content, "application/gpx+xml")})

    def test_invalid_later_track_has_no_partial_commit_on_retry(self) -> None:
        for _ in range(2):
            response = self.import_gpx(self.gpx(second_latitude="91"))
            self.assertEqual(response.status_code, 422)
            self.assertIn("track 2", response.json()["detail"])
        self.assertEqual(self.pool.transactions, 0)
        self.assertEqual(self.pool.committed, [])

    def test_non_numeric_coordinate_and_long_name_reject_before_writing(self) -> None:
        for content in (self.gpx(second_latitude="invalid"), self.gpx(second_name="x" * 201)):
            self.assertEqual(self.import_gpx(content).status_code, 422)
        self.assertEqual(self.pool.transactions, 0)

    def test_valid_tracks_commit_together(self) -> None:
        response = self.import_gpx(self.gpx())
        self.assertEqual(response.status_code, 201, response.text)
        self.assertEqual(response.json()["count"], 2)
        self.assertEqual(len(set(response.json()["created"])), 2)
        self.assertEqual(self.pool.committed, ["first", "second"])
        self.assertEqual(self.pool.transactions, 1)

    def test_database_failure_rolls_back_the_entire_import(self) -> None:
        self.pool.fail_on = 2
        self.assertEqual(self.import_gpx(self.gpx()).status_code, 500)
        self.assertEqual(self.pool.transactions, 1)
        self.assertEqual(self.pool.committed, [])

    def test_gpx_description_round_trip_and_incomplete_segments(self):
        note = "Trail <coast> & lake\n山"
        xml = self.api.gpx_document([{"properties": {"name": "walk", "note": note},
                                     "geometry": {"type": "LineString", "coordinates": [[1, 2], [3, 4]]}}])
        short = '<trkseg><trkpt lon="0" lat="1"/></trkseg>'
        xml = xml.replace("</trk>", short + "</trk><trk>" + short + "</trk>")
        with patch.object(self.api, "commit_gpx", return_value={"created": ["x"], "count": 1}) as commit:
            response = self.import_gpx(xml.encode())
            self.assertEqual(response.status_code, 201, response.text)
            self.assertEqual(commit.call_args.args[0][0].note, note)
            self.assertEqual(response.json()["skippedTracks"], 1)
            self.assertEqual(response.json()["skippedSegments"], 1)
            self.assertEqual(self.import_gpx(xml.replace("Trail", "X" * 10001).encode()).status_code, 422)
            commit.assert_called_once()

    def test_collection_conflicts_do_not_mask_database_errors(self):
        with patch.object(self.api, "pool", MagicMock()) as pool:
            execute = pool.connection.return_value.__enter__.return_value.execute
            body = {"name": "duplicate"}
            self.assertEqual(self.client.put("/collections/a", json=body).status_code, 428)
            execute.assert_not_called()
            body["updated_at"] = "2026-12-12T07:05:00+00:00"
            execute.side_effect = self.api.UniqueViolation("duplicate")
            for request, url in ((self.client.post, "/collections"), (self.client.put, "/collections/a")):
                response = request(url, json=body)
                self.assertEqual(response.status_code, 409)
                self.assertEqual(response.json()["detail"]["code"], "collection_name_taken")
            execute.side_effect = RuntimeError("service unavailable")
            self.assertEqual(self.client.post("/collections", json=body).status_code, 500)

    def test_invalid_xml_has_no_transaction(self) -> None:
        self.assertEqual(self.import_gpx(b"<gpx>").status_code, 422)
        self.assertEqual(self.pool.transactions, 0)

    def test_cancel_survives_worker_with_a_stale_queue_snapshot(self):
        job = dict(id="queue-fixture", resourceId="weather", operation="weather", action="update",
                   status="queued", cancelRequested=False, attempts=0, maxAttempts=1,
                   finishedAt=None, message="queued")
        jobs = self.api.MAINTENANCE_ROOT / "jobs"
        path = jobs / "queue-fixture.json"
        self.api.write_json_file(path, job)
        self.api.write_json_file(jobs.parent / "selected.fixture", job)
        with patch.object(self.api, "maintenance_worker_state", return_value={"online": True, "schemaVersion": 2}):
            self.assertEqual(self.client.delete("/maintenance/jobs/queue-fixture").status_code, 409)
            self.assertFalse(path.with_suffix(".cancel").exists())
        result = self.client.delete("/maintenance/jobs/queue-fixture")
        self.assertEqual(result.status_code, 200)
        self.assertEqual(result.json()["status"], "cancelled")
        self.assertEqual(self.api.maintenance_jobs()[0]["status"], "cancelled")
        completed = subprocess.run(
            ["pwsh", "-NoProfile", "-File", str(PROJECT_ROOT / "tests" / "worker-cancel.ps1"),
             "-Fixture", str(jobs.parent)], capture_output=True, timeout=20,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(self.api.read_json_file(path)["status"], "cancelled")
        self.assertEqual(self.client.delete("/maintenance/jobs/queue-fixture").status_code, 409)
        self.assertFalse((jobs.parent / "launched").exists())

    def test_activation_journal_hides_current_pack_and_changes_cache_revision(self) -> None:
        with tempfile.TemporaryDirectory() as directory, patch.object(self.api, "MAP_PACK_ROOT", Path(directory)):
            root = Path(directory)
            (root / "test.pmtiles").write_bytes(b"base")
            (root / "test.details.pmtiles").write_bytes(b"details")
            (root / "test.manifest.json").write_text(json.dumps({
                "product": {"bytes": 4}, "details": {"file": "test.details.pmtiles", "bytes": 7},
            }), encoding="utf-8")
            dataset = {"id": "test", "url": "/maps/test.pmtiles", "manifestUrl": "/maps/test.manifest.json"}
            before_revision = self.api.resource_inventory_revision()
            before = self.api.map_pack_state(dataset, disabled_pack_ids=set())
            self.assertTrue(before["installed"])
            self.assertTrue(before["richDetailsReady"])
            journal = root / "test.activation.json"
            journal.write_text('{"phase":"committed"}', encoding="utf-8")
            during_revision = self.api.resource_inventory_revision()
            during = self.api.map_pack_state(dataset, disabled_pack_ids=set())
            self.assertNotEqual(during_revision, before_revision)
            self.assertTrue(during["activationPending"])
            self.assertFalse(during["installed"])
            self.assertFalse(during["enabled"])
            self.assertIsNone(during["detailsUrl"])
            with patch.object(self.api, "map_catalog", return_value={"datasets": [dataset]}):
                response = self.client.get("/map-packs/test/manifest")
            self.assertEqual(response.status_code, 409)
            journal.unlink()
            self.assertNotEqual(self.api.resource_inventory_revision(), during_revision)
            self.assertTrue(self.api.map_pack_state(dataset, disabled_pack_ids=set())["installed"])

    def test_pack_changed_during_snapshot_is_not_exposed_as_installed(self) -> None:
        with tempfile.TemporaryDirectory() as directory, patch.object(self.api, "MAP_PACK_ROOT", Path(directory)):
            root = Path(directory)
            product = root / "test.pmtiles"
            product.write_bytes(b"old")
            manifest_text = '{"product":{"bytes":3}}'
            (root / "test.manifest.json").write_text(manifest_text, encoding="utf-8")
            decode = json.loads

            def decode_and_activate(text, *args, **kwargs):
                result = decode(text, *args, **kwargs)
                if text == manifest_text:
                    product.write_bytes(b"new version")
                return result

            with patch.object(self.api.json, "loads", side_effect=decode_and_activate):
                state = self.api.map_pack_state({
                    "id": "test", "url": "/maps/test.pmtiles", "manifestUrl": "/maps/test.manifest.json",
                }, disabled_pack_ids=set())
            self.assertTrue(state["activationPending"])
            self.assertFalse(state["installed"])


class RecoveryRegressionTests(IsolatedApiModule):
    def test_terrain_miss_and_positive_tiles_expire_with_manifest(self):
        api = self.api
        base = Path(self.directory.name) / "grid"
        base.mkdir()
        grid = base / "N31E120.hgt"
        tile = "/terrain/12/3418/1668.png"
        point = "/elevation?longitude=120.45&latitude=31.65"
        with patch.object(api, "ELEVATION_ROOT", base), self._client() as client:
            self.assertEqual(client.get(point).status_code, 404)
            self.assertEqual(client.get(tile).status_code, 200)
            for height in (123, 456):
                grid.write_bytes(height.to_bytes(2, "big") * (1201 * 1201))
                api.write_json_file(base / "elevation.manifest.json", {"revision": str(height) * height})
                self.assertEqual(client.get(point).json()["elevation_m"], height)
                response = client.get(tile)
                self.assertEqual(response.headers["cache-control"], "no-cache")
                pixel = Image.open(BytesIO(response.content)).getpixel((128, 128))
                self.assertEqual(pixel[0] * 256 + pixel[1] - 32768, height)

    @contextmanager
    def _client(self):
        client = TestClient(self.api.app)
        try:
            yield client
        finally:
            client.close()

    def test_noop_sync_reuses_tiles_and_retention_preserves_unrelated_files(self):
        api = self.api
        base = Path(self.directory.name) / "revision-cache"
        grids, cache = base / "hgt", base / "tiles"
        grids.mkdir(parents=True)
        (cache / "unrelated").mkdir(parents=True)
        grid = grids / "N31E120.hgt"
        grid.write_bytes(b"\x00\x7b" * (1201 * 1201))
        with patch.object(api, "ELEVATION_ROOT", grids), patch.object(api, "TERRAIN_CACHE_ROOT", cache), self._client() as client:
            for n in range(5):
                api.write_json_file(grids / "elevation.manifest.json", {"generatedAt": str(n)})
                self.assertEqual(client.get("/terrain/12/3418/1668.png").status_code, 200)
            self.assertEqual(len(list(cache.rglob("*.png"))), 1)
            for n in range(4):
                os.utime(grid, (100 + n, 100 + n))
                api.write_json_file(grids / "elevation.manifest.json", {"generatedAt": "next" + str(n)})
                self.assertEqual(client.get("/terrain/12/3418/1668.png").status_code, 200)
            self.assertLessEqual(len(list(cache.rglob("*.png"))), 2)
            self.assertTrue((cache / "unrelated").exists())

    def test_backup_disk_failure_does_not_break_map_revision(self):
        api = self.api
        root = Path(self.directory.name) / "removable"
        archive = root / "snapshot" / "docker" / "terrasys-images.tar"
        archive.parent.mkdir(parents=True)
        with patch.object(api, "OFFLINE_KIT_ROOT", root):
            empty = api.resource_inventory_revision()
            archive.write_bytes(b"images")
            complete = api.resource_inventory_revision()
            self.assertNotEqual(empty, complete)
            disk = MagicMock()
            disk.iterdir.side_effect = PermissionError("disk unavailable")
            with patch.object(api, "OFFLINE_KIT_ROOT", disk):
                self.assertNotEqual(api.resource_inventory_revision(), complete)
            self.assertEqual(api.resource_inventory_revision(), complete)

    def test_old_receipt_does_not_count_as_a_verified_kit(self):
        api = self.api
        kit = Path(self.directory.name) / "receipts"
        api.write_json_file(kit / "manifest.json", {})
        receipt = dict(schemaVersion=1, status="verified", rebuildReady=True, manifestSha256=api.sha256_file(kit / "manifest.json"))
        api.write_json_file(kit / "verification.json", receipt)
        self.assertFalse(api.offline_kit_is_verified(kit))
        api.write_json_file(kit / "verification.json", dict(receipt, schemaVersion=2, capabilities=["personal", "rebuild-ready"]))
        self.assertFalse(api.offline_kit_is_verified(kit))
        api.write_json_file(kit / "verification.json", dict(receipt, schemaVersion=3, capabilities=["personal", "rebuild-ready"]))
        self.assertTrue(api.offline_kit_is_verified(kit))

    def test_unreadable_kits_and_cached_upstream_error_leave_usable_inventory(self):
        api = self.api
        root = Path(self.directory.name) / "disk"
        url = "https://download.geofabrik.de/test.state.txt"
        dataset = {"id": "demo", "name": "Demo", "kind": "province", "url": "/tiles/demo.pmtiles",
                   "manifestUrl": "/tiles/demo.manifest.json", "bounds": [1, 1, 2, 2],
                   "members": [], "sourceProfile": {"stateUrl": url}}
        with (
            patch.multiple(api, **{key: root / key for key, value in vars(api).items()
                                   if key.endswith(("_ROOT", "_PATH")) and isinstance(value, Path)}),
            patch.object(api, "map_catalog", return_value={"datasets": [dataset]}),
            patch.object(api, "upstream_available", return_value=False),
            patch.object(api, "pool", MagicMock()) as pool,
        ):
            pool.connection.return_value.__enter__.return_value.execute.return_value.fetchone.return_value = {
                "bytes": 1, "places": 0, "tracks": 0, "media": 0}
            api.MEDIA_ROOT.mkdir(parents=True)
            api.OFFLINE_KIT_ROOT.mkdir()
            api.write_json_file(api.MAINTENANCE_ROOT / "upstream-state.json", {
                "sources": {url: {"sequenceNumber": "12", "error": "offline"}}})
            api.write_json_file(api.MAP_PACK_ROOT / "demo.manifest.json", {
                "product": {"bytes": 4}, "details": {"bytes": 1, "file": "demo.details.pmtiles"},
                "source": {"sha256": "b", "sequenceNumber": "11"}})
            (api.MAP_PACK_ROOT / "demo.pmtiles").write_bytes(b"base")
            (api.MAP_PACK_ROOT / "demo.details.pmtiles").write_bytes(b"d")
            original = Path.iterdir

            def unreadable(path):
                if path == api.OFFLINE_KIT_ROOT:
                    raise PermissionError("test")
                return original(path)

            with patch.object(Path, "iterdir", unreadable):
                result = api.build_resource_inventory(False)
                self.assertTrue(api.RESOURCE_INVENTORY_CACHE_PATH.is_file())
                item = next(i for group in result["localGroups"] for i in group["items"] if i["id"] == "offline-kits")
                self.assertIn("暂不可读", item["subtitle"])
                row = next(check for check in result["updateChecks"] if check["id"] == "demo")
                self.assertEqual((row["statusKind"], row["updateAvailable"]), ("unknown", False))
                pack = api.build_map_pack_payload()["packs"][0]
                self.assertEqual((pack["updateStatus"], pack["updateAvailable"]), ("unknown", False))
            self.assertNotEqual(api.resource_inventory_revision(), result["resourceRevision"])

    def test_active_index_inventory_ignores_unpublished_source(self):
        api = self.api
        root = Path(self.directory.name) / "inventory"
        catalog = {"datasets": [{"id": "demo", "name": "Demo", "kind": "province", "url": "/tiles/demo.pmtiles",
                                 "manifestUrl": "/tiles/demo.manifest.json", "bounds": [1, 1, 2, 2], "members": []}]}
        with (
            patch.multiple(api, **{key: root / key for key, value in vars(api).items()
                                   if key.endswith(("_ROOT", "_PATH")) and isinstance(value, Path)}),
            patch.object(api, "map_catalog", return_value=catalog),
            patch.object(api, "upstream_available", return_value=True),
            patch.object(api, "pool", MagicMock()) as pool,
        ):
            pool.connection.return_value.__enter__.return_value.execute.return_value.fetchone.return_value = {
                "bytes": 1, "places": 0, "tracks": 0, "media": 0}
            api.MEDIA_ROOT.mkdir(parents=True)
            api.write_json_file(api.MAP_PACK_ROOT / "demo.manifest.json", {
                "product": {"bytes": 12}, "details": {"bytes": 14, "file": "demo.details.pmtiles"}, "source": {"sha256": "b"}})
            (api.MAP_PACK_ROOT / "demo.pmtiles").write_bytes(b"PMTiles-base")
            (api.MAP_PACK_ROOT / "demo.details.pmtiles").write_bytes(b"PMTiles-detail")
            api.write_json_file(api.CAPABILITY_MANIFEST_PATH, {"product": {"sha256": "b"}, "inputs": [{"id": "demo", "sha256": "b"}]})
            def publish(version):
                api.write_json_file(api.SHARED_INDEX_STATE_PATH, {
                    "strategy": "blue-green", "status": "active", "active": {"nominatimVolume": "nom"},
                    "lastBuildMapAvailable": True, "sourceSha256": version, "inputs": [{"id": "demo", "sha256": version}]})
            publish("a")
            inv = api.build_resource_inventory(False)
            self.assertEqual(inv["capabilityPackIds"], [])
            self.assertTrue(next(row for row in inv["updateChecks"] if row["id"] == "shared-capabilities")["updateAvailable"])
            publish("new-version")
            self.assertNotEqual(inv["resourceRevision"], api.resource_inventory_revision())
            publish("b")
            self.assertEqual(api.build_resource_inventory(False)["capabilityPackIds"], ["demo"])

    def test_profile_preserves_full_distance_on_a_zigzag(self):
        points = [[118 + (i % 2) * .0001, 32 + (i // 2) * .0001] for i in range(201)]
        total = sum(self.api.haversine_meters(a, b) for a, b in zip(points, points[1:]))
        with patch.object(self.api, "elevation_at", return_value=None):
            samples = self.api.route_profile(points)
        self.assertLess(len(samples), len(points))
        self.assertAlmostEqual(samples[-1]["distance_m"], total, places=1)
        self.assertIsNone(samples[-1]["elevation_m"])

    def test_concurrent_rollback_pins_one_target_and_job(self):
        api = self.api
        root = Path(self.directory.name) / "rollback"
        root.mkdir()
        target = root / "demo.previous.manifest.json"
        target.write_text("{}", encoding="utf8")
        barrier = Barrier(4)
        def submit(_):
            barrier.wait(timeout=5)
            return api.create_maintenance_job(api.MaintenanceJobInput(resourceId="demo", action="rollback"))
        with (
            patch.object(api, "MAINTENANCE_ROOT", root),
            patch.object(api, "MAP_PACK_ROOT", root),
            patch.object(api, "map_catalog", return_value={}),
            patch.object(api, "map_pack_state_for_id", return_value={"installed": True, "rollbackReady": True}),
            patch.object(api, "maintenance_worker_state", return_value={"online": True, "schemaVersion": 4}),
            ThreadPoolExecutor(4) as workers,
        ):
            jobs = list(workers.map(submit, range(4)))
            self.assertEqual(len({job["id"] for job in jobs}), 1)
            self.assertEqual(len(api.maintenance_jobs()), 1)
            self.assertEqual(jobs[0]["targetManifestSha256"], api.sha256_file(target))

    def test_retry_keeps_committed_rollback_identity_and_rejects_expired_targets(self):
        api = self.api
        root = Path(self.directory.name) / "retry"
        root.mkdir()
        active, previous = root / "demo.manifest.json", root / "demo.previous.manifest.json"
        active.write_text("A")
        previous.write_text("B")
        job = {"id": "first", "resourceId": "demo", "action": "rollback", "status": "failed",
               "targetManifestSha256": api.sha256_file(active)}
        with (
            patch.object(api, "MAINTENANCE_ROOT", root), patch.object(api, "MAP_PACK_ROOT", root),
            patch.object(api, "map_catalog", return_value={}),
            patch.object(api, "map_pack_state_for_id", return_value={"installed": True, "rollbackReady": False}) as lookup,
            patch.object(api, "maintenance_worker_state", return_value={"online": True, "schemaVersion": 4}),
            self._client() as client,
        ):
            api.write_json_file(root / "jobs/first.json", job)
            response = client.post("/maintenance/jobs/first/retry")
            self.assertEqual(response.status_code, 202)
            retry = response.json()
            self.assertEqual(retry["targetManifestSha256"], job["targetManifestSha256"])
            self.assertEqual(retry["followUpOriginId"], job["id"])
            api.write_json_file(root / "jobs" / (retry["id"] + ".json"), dict(retry, status="failed"))
            lookup.return_value["rollbackReady"] = True
            active.write_text("C")
            self.assertEqual(client.post("/maintenance/jobs/first/retry").status_code, 409)
            job.pop("targetManifestSha256")
            api.write_json_file(root / "jobs/first.json", job)
            self.assertEqual(client.post("/maintenance/jobs/first/retry").status_code, 409)

    def test_pending_upstream_refresh_survives_local_scan(self):
        api = self.api
        entered, release, finished = Event(), Event(), Event()
        modes = []
        def build(check_upstream=False):
            modes.append(check_upstream)
            entered.set()
            release.wait(5)
            if check_upstream:
                finished.set()
            return {"resourceRevision": "stable"}
        with patch.object(api, "build_resource_inventory", side_effect=build), patch.object(api, "resource_inventory_revision", return_value="stable"):
            api.schedule_resource_inventory_refresh(False)
            self.assertTrue(entered.wait(3))
            api.schedule_resource_inventory_refresh(True)
            api.schedule_resource_inventory_refresh(True)
            release.set()
            self.assertTrue(finished.wait(3))
            self.assertTrue(api.RESOURCE_INVENTORY_REFRESH_LOCK.acquire(timeout=3))
            api.RESOURCE_INVENTORY_REFRESH_LOCK.release()
            self.assertEqual(modes, [False, True])

    def test_recovered_index_requires_verified_record_and_matches_inputs(self):
        api = self.api
        root = Path(self.directory.name) / "indexes"
        state = root / "shared-index-state.json"
        inputs = [{"id": "demo", "sha256": "abc"}]
        api.write_json_file(root / "demo.manifest.json", {"source": {"sha256": "abc"}})
        (root / "demo.pmtiles").write_bytes(b"PMTiles-fixture")
        catalog = {"datasets": [{"id": "demo", "url": "/tiles/demo.pmtiles", "manifestUrl": "/tiles/demo.manifest.json"}]}
        with (
            patch.object(api, "MAP_PACK_ROOT", root), patch.object(api, "SHARED_INDEX_STATE_PATH", state),
            patch.object(api, "map_catalog", return_value=catalog),
            patch.object(api, "capability_manifest", return_value={"inputs": inputs}),
            patch.object(api, "upstream_available", return_value=True),
            patch.object(api, "nominatim_search", return_value=[{"name": "demo"}]),
            patch.object(api, "upstream_json", return_value={"trip": {"legs": [{"shape": [[118, 32], [118.1, 32]]}]}}),
            self._client() as client,
        ):
            def statuses():
                locations = [{"longitude": lon, "latitude": 32} for lon in (118, 118.1)]
                return client.get("/geocode?q=example").status_code, client.post("/route", json={"locations": locations}).status_code
            self.assertEqual(statuses(), (503, 503))
            api.write_json_file(state, {"strategy": "blue-green", "status": "active", "lastBuildMapAvailable": True,
                                        "active": {"nominatimVolume": "new", "valhallaPath": "local"}, "inputs": inputs})
            self.assertEqual(statuses(), (200, 200))


class MediaTests(IsolatedApiModule):
    def setUp(self):
        root = Path(self.directory.name) / self._testMethodName
        for name in ("MEDIA_ROOT", "EXPORT_ROOT", "MAINTENANCE_ROOT"):
            path = root / name
            path.mkdir(parents=True, exist_ok=True)
            patcher = patch.object(self.api, name, path)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.client = TestClient(self.api.app, raise_server_exceptions=False)
        self.addCleanup(self.client.close)
        self.rows = []
        self.fail_owner = False
        self.block_commit = False
        self.pool = MagicMock()
        self.pool.connection.side_effect = self.connection
        patcher = patch.object(self.api, "pool", self.pool)
        patcher.start()
        self.addCleanup(patcher.stop)
        image = BytesIO()
        Image.new("RGB", (1, 1)).save(image, "PNG")
        self.content = image.getvalue()

    @contextmanager
    def connection(self):
        pending = self.rows.copy()
        def execute(sql, params=()):
            stmt = " ".join(sql.split())
            result = MagicMock()
            result.fetchall.return_value = []
            if stmt.startswith("INSERT INTO app.media"):
                pending.append(dict(id=params[0], stored_path=params[4], byte_size=params[6], sha256=params[7]))
            elif stmt.startswith("SELECT id FROM app.") and stmt.endswith("FOR UPDATE"):
                result.fetchone.return_value = {"id": params[0]}
            elif stmt.startswith(("DELETE FROM app.places", "DELETE FROM app.tracks")):
                if self.fail_owner:
                    raise RuntimeError("cannot delete parent")
                pending.clear()  # ON DELETE CASCADE
                result.fetchone.return_value = {"id": params[0]}
            elif stmt.startswith("DELETE FROM app.media WHERE id="):
                result.fetchone.return_value = pending.pop(next(i for i, row in enumerate(pending) if row["id"] == params[0]))
            elif stmt.startswith("SELECT DISTINCT stored_path"):
                result.fetchall.return_value = [row for row in pending if row["stored_path"] in params[0]]
            elif stmt.startswith("SELECT stored_path FROM app.media") or "FROM app.media ORDER BY" in stmt:
                result.fetchall.return_value = pending.copy()
            elif not stmt.startswith(("LOCK TABLE", "SET TRANSACTION", "SELECT ")):
                raise AssertionError(stmt)
            return result
        conn = MagicMock()
        conn.execute.side_effect = execute
        yield conn
        if self.block_commit:
            raise RuntimeError("commit failed")
        self.rows = pending

    def upload(self, name="fixture.png"):
        return self.client.post("/media?place_id=p", files={"file": (name, self.content, "image/png")})

    def test_failed_upload_commit_leaves_retryable_intent_and_respects_shared_content(self):
        for shared in (False, True):
            if shared:
                self.assertEqual(self.upload().status_code, 201)
            self.block_commit = True
            self.assertEqual(self.upload().status_code, 500)
            self.block_commit = False
            receipts = self.api.MAINTENANCE_ROOT / "media-cleanup"
            self.assertEqual(len(list(receipts.glob("*.json"))), 1)
            self.api.retry_media_cleanup()
            self.assertEqual(len(list(self.api.MEDIA_ROOT.rglob("*.png"))), int(shared))
            self.assertEqual(list(receipts.glob("*.json")), [])

    def test_owner_delete_and_failed_commit_keep_photos(self):
        self.assertEqual(self.upload().status_code, 201)
        photo = self.api.MEDIA_ROOT / self.rows[0]["stored_path"]
        for owner in ("places", "tracks"):
            for self.fail_owner, self.block_commit in ((True, False), (False, True)):
                self.assertEqual(self.client.delete(f"/{owner}/p").status_code, 500)
                self.assertEqual(photo.read_bytes(), self.content)
                self.assertEqual(len(self.rows), 1)
        self.fail_owner = self.block_commit = False
        self.api.retry_media_cleanup()
        self.assertTrue(photo.exists())
        self.assertEqual(self.client.delete("/places/p").status_code, 200)
        self.assertFalse(photo.exists())

    def test_cleanup_retries_and_respects_physical_paths(self):
        for name in ("one.png", "two.png", "third.gif"):
            self.assertEqual(self.upload(name).status_code, 201)
        a, b, c = self.rows
        path = (self.api.MEDIA_ROOT / a["stored_path"]).resolve()
        self.assertEqual(self.client.delete("/media/" + a["id"]).status_code, 200)
        self.assertTrue(path.exists())
        original = Path.unlink
        def fail_photo(file, *args, **kwargs):
            if file == path:
                raise OSError("busy")
            return original(file, *args, **kwargs)
        with patch.object(Path, "unlink", fail_photo), self.assertLogs(level="ERROR"):
            self.assertEqual(self.client.delete("/media/" + b["id"]).status_code, 200)
        self.assertTrue(path.exists())
        self.api.retry_media_cleanup()
        self.assertFalse(path.exists())
        self.assertTrue((self.api.MEDIA_ROOT / c["stored_path"]).exists())
        self.assertEqual(self.client.delete("/media/" + c["id"]).status_code, 200)
        self.assertFalse(list(self.api.MEDIA_ROOT.glob("*/*")))

    def test_interrupted_upload_and_existing_corruption_are_repaired(self):
        digest = hashlib.sha256(self.content).hexdigest()
        path = self.api.MEDIA_ROOT / digest[:2] / (digest + ".png")
        with patch.object(self.api.os, "fsync", side_effect=OSError("disk full")):
            self.assertEqual(self.upload().status_code, 500)
        self.assertFalse(list(path.parent.iterdir()))
        self.assertEqual(self.rows, [])
        for damaged in (self.content[:5], bytes(len(self.content))):
            path.write_bytes(damaged)
            self.assertEqual(self.upload().status_code, 201)
            self.assertEqual(path.read_bytes(), self.content)

    def test_archive_fails_closed_on_missing_or_corrupt_content(self):
        self.assertEqual(self.upload().status_code, 201)
        path = self.api.MEDIA_ROOT / self.rows[0]["stored_path"]
        path.unlink()
        for content in (None, bytes(len(self.content))):
            if content is not None:
                path.write_bytes(content)
            self.assertEqual(self.client.get("/export/archive").status_code, 409)
            self.assertFalse(list(self.api.EXPORT_ROOT.iterdir()))

    def test_export_cleanup_after_disconnect_cancel_and_process_exit(self):
        async def deliver(response, error):
            async def send(message):
                if message["type"] == "http.response.body":
                    raise error
            await response({"type": "http", "method": "GET", "headers": []}, None, send)

        for error in (ConnectionResetError(), asyncio.CancelledError()):
            response = self.api.export_personal_archive()
            with self.assertRaises(type(error)):
                asyncio.run(deliver(response, error))
            self.assertFalse(response.path.exists())
        expired = self.api.EXPORT_ROOT / ("TerraSys-personal-" + "a" * 32 + ".zip")
        keep = [self.api.EXPORT_ROOT / "TerraSys-personal-20261212-103000.zip",
                self.api.EXPORT_ROOT / ("TerraSys-personal-" + "b" * 32 + ".zip")]
        for path in (expired, *keep):
            path.touch()
        for path in (expired, keep[0]):
            os.utime(path, (1_700_000_000, 1_700_000_000))
        self.api.prune_expired_exports()
        self.assertFalse(expired.exists())
        self.assertTrue(all(path.exists() for path in keep))

    def test_same_second_downloads_keep_separate_snapshots_until_sent(self):
        self.assertEqual(self.upload().status_code, 201)
        with patch.object(self.api, "datetime") as clock:
            clock.now.return_value = datetime(2026, 12, 11)
            first = self.api.export_personal_archive()
            self.rows.clear()
            second = self.api.export_personal_archive()
        self.assertNotEqual(first.path, second.path)
        self.assertEqual(first.filename, second.filename)
        async def deliver(response):
            data = bytearray()
            async def send(message):
                data.extend(message.get("body", b""))
            await response({"type": "http", "method": "GET", "headers": []}, None, send)
            return data
        for response, count in ((first, 1), (second, 0)):
            with zipfile.ZipFile(BytesIO(asyncio.run(deliver(response)))) as archive:
                manifest = json.loads(archive.read("manifest.json"))
                self.assertEqual(manifest["counts"]["media"], count)
                self.assertEqual(len([p for p in archive.namelist() if p.startswith("media/")]), count)
                for item in manifest["files"]:
                    self.assertEqual(hashlib.sha256(archive.read(item["path"])).hexdigest(), item["sha256"])
            self.assertFalse(response.path.exists())


@unittest.skipUnless(os.environ.get("TERRASYS_TEST_DATABASE_URL"), "Requires an empty, disposable terrasys_reliability_test PostGIS database")
class PostgisReliabilityTests(IsolatedApiModule):
    """Opt-in real SQL checks. Never falls back to the application's DATABASE_URL."""

    @classmethod
    def setUpClass(cls) -> None:
        super().setUpClass()
        import psycopg
        from psycopg.conninfo import conninfo_to_dict
        from psycopg.rows import dict_row

        dsn = os.environ["TERRASYS_TEST_DATABASE_URL"]
        if conninfo_to_dict(dsn).get("dbname") != "terrasys_reliability_test":
            raise RuntimeError("Refusing to use any database other than terrasys_reliability_test")
        cls.connection = psycopg.connect(dsn, connect_timeout=5, row_factory=dict_row)
        cls.addClassCleanup(cls.connection.close)
        if cls.connection.execute("SELECT current_database() AS name").fetchone()["name"] != "terrasys_reliability_test":
            raise RuntimeError("Unexpected database; no application tables will be touched")
        if cls.connection.execute("SELECT 1 FROM pg_namespace WHERE nspname='app'").fetchone():
            raise RuntimeError("The test database must be empty: refusing to touch an existing app schema")
        # Everything, including migrations, stays in this uncommitted transaction.
        for migration in sorted((PROJECT_ROOT / "services" / "postgis" / "migrations").glob("*.sql")):
            cls.connection.execute(migration.read_text(encoding="utf-8"))

    def setUp(self) -> None:
        connection = self.connection
        connection.execute("SAVEPOINT reliability_case")

        def rollback_case() -> None:
            connection.execute("ROLLBACK TO SAVEPOINT reliability_case")
            connection.execute("RELEASE SAVEPOINT reliability_case")

        self.addCleanup(rollback_case)

        class Pool:
            @contextmanager
            def connection(self):
                with connection.transaction():
                    yield connection

        patcher = patch.object(self.api, "pool", Pool())
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_collection_compare_and_swap_and_duplicate_names(self):
        client = TestClient(self.api.app)
        first = client.post("/collections", json={"name": "test-a"}).json()
        url = f"/collections/{first['id']}"
        self.assertEqual(client.post("/collections", json={"name": "test-b"}).status_code, 201)
        updated = client.put(url, json={**first, "note": "retained"})
        self.assertEqual(updated.status_code, 200, updated.text)
        self.assertNotEqual(first["updated_at"], updated.json()["updated_at"])
        stale = client.put(url, json={**first, "name": "stale"})
        self.assertEqual(stale.status_code, 409)
        self.assertEqual(stale.json()["detail"]["code"], "collection_changed")
        duplicate = client.put(url, json={**updated.json(), "name": "test-b"})
        self.assertEqual(duplicate.status_code, 409)
        self.assertEqual(duplicate.json()["detail"]["code"], "collection_name_taken")
        self.assertEqual(client.put(url, json={**updated.json(), "name": "new"}).status_code, 200)
        row = next(x for x in client.get("/collections").json() if x["id"] == first["id"])
        self.assertEqual(row["note"], "retained")

    def test_metadata_only_edit_preserves_exact_point_and_explicit_move_still_works(self):
        place = self.api.create_place(self.api.PlaceInput(name="A", longitude=118.895741238, latitude=32.052721912))
        def coords():
            return self.connection.execute(
                "SELECT ST_X(geom) AS x, ST_Y(geom) AS y FROM app.places WHERE id=%s", [place["id"]]
            ).fetchone()
        original = coords()
        update = self.api.PlaceUpdate(name="A", note="changed", version=place["version"],
                                      longitude=118.8954163, latitude=32.0528988, preserve_geometry=True)
        result = self.api.update_place(place["id"], update)
        self.assertEqual(coords(), original)
        update.version = result["version"]
        update.preserve_geometry = False
        self.api.update_place(place["id"], update)
        self.assertEqual(coords(), {"x": update.longitude, "y": update.latitude})

    def test_retry_lost_gpx_response_returns_original_ids(self):
        client = TestClient(self.api.app)
        self.addCleanup(client.close)

        def post(content):
            return client.post("/imports/gpx", headers={"Idempotency-Key": "retry-fixture"},
                               files={"file": ("one.gpx", content, "application/gpx+xml")})

        result = post(IsolatedApiTests.gpx())
        self.assertEqual(result.status_code, 201, result.text)
        self.assertEqual(post(IsolatedApiTests.gpx()).json(), result.json())
        self.assertEqual(post(IsolatedApiTests.gpx(second_name="different")).status_code, 409)
        self.assertEqual(self.connection.execute("SELECT count(*) AS n FROM app.tracks").fetchone()["n"], 2)
        # Pre-009 backups recreate app but leave any later public table intact.
        # Replaying the migration must discard receipts for missing tracks.
        self.connection.execute("DELETE FROM app.tracks WHERE id=%s", [result.json()["created"][0]])
        migration = PROJECT_ROOT / "services/postgis/migrations/009_gpx_import_receipts.sql"
        self.connection.execute(migration.read_text(encoding="utf-8"))
        self.assertFalse(self.connection.execute("SELECT 1 FROM public.terrasys_gpx_import_receipts").fetchone())

    def test_real_cascade_failure_and_shared_media_cleanup(self) -> None:
        place = self.api.create_place(self.api.PlaceInput(name="fixture", longitude=1, latitude=2))
        track = self.api.insert_track(self.api.TrackInput(
            name="owner", geometry={"type": "LineString", "coordinates": [[1, 2], [2, 3]]},
        ))
        image = BytesIO()
        Image.new("RGB", (1, 1)).save(image, "PNG")
        for owner in ((place["id"], None), (None, track)):
            self.api.store_media(image.getvalue(), "test.png", "image/png", *owner, "")
        path = self.api.MEDIA_ROOT / self.connection.execute("SELECT stored_path FROM app.media LIMIT 1").fetchone()["stored_path"]
        with patch.object(self.api, "queue_media_cleanup", side_effect=OSError("out of space")):
            with self.assertRaises(OSError):
                self.api.delete_place(place["id"])
        self.assertEqual(self.connection.execute("SELECT count(*) AS n FROM app.media").fetchone()["n"], 2)
        self.api.delete_place(place["id"])
        self.assertTrue(path.is_file())
        self.api.delete_track(track)
        self.assertFalse(path.exists())

    def test_track_search_uses_first_point_at_antimeridian(self):
        track_id = self.api.insert_track(self.api.TrackInput(
            name="date-line-fixture", geometry={"type": "MultiLineString",
                "coordinates": [[[179.9, 51.1], [-179.9, 51.1]], [[-179.6, 51.1], [-179.5, 51.2]]]},
        ))
        row = self.api.search("date-line-fixture", 1)["results"][0]
        self.assertEqual(row["id"], track_id)
        self.assertAlmostEqual(row["longitude"], 179.9)
        self.assertAlmostEqual(row["latitude"], 51.1)

    def test_create_and_update_track_store_ground_distance(self) -> None:
        track_id = self.api.insert_track(self.api.TrackInput(
            name="distance fixture", geometry={"type": "LineString", "coordinates": [[118, 32], [118.005, 32]]},
        ))
        row = self.connection.execute("SELECT distance_m, version FROM app.tracks WHERE id=%s", [track_id]).fetchone()
        self.assertGreater(row["distance_m"], 470)
        self.assertLess(row["distance_m"], 475)
        self.api.update_track(track_id, self.api.TrackInput(
            name="distance fixture", version=row["version"],
            geometry={"type": "LineString", "coordinates": [[118, 60], [118.005, 60]]},
        ))
        updated = self.connection.execute("SELECT distance_m FROM app.tracks WHERE id=%s", [track_id]).fetchone()
        self.assertGreater(updated["distance_m"], 275)
        self.assertLess(updated["distance_m"], 285)

    def test_nearby_includes_east_west_points_and_crosses_dateline(self) -> None:
        cases = [([118, 32], [118.005, 32]), ([118, 60], [118.008, 60]), ([179.999, 0], [-179.999, 0])]
        for index, (center, candidate) in enumerate(cases):
            identifier = f"nearby-fixture-{index}"
            self.connection.execute(
                "INSERT INTO app.reference_places (id,name,search_text,geom) VALUES (%s,%s,%s,ST_SetSRID(ST_MakePoint(%s,%s),4326))",
                [identifier, identifier, identifier, *candidate],
            )
            result = self.api.nearby_reference_places(
                longitude=center[0], latitude=center[1], radius_m=500, category="", limit=24,
            )
            self.assertIn(identifier, {row["id"] for row in result["results"]})
            self.assertTrue(all(row["details"]["distance_m"] <= 500 for row in result["results"]))

    def test_distance_migration_corrects_existing_tracks_only_once(self) -> None:
        track_id = self.api.insert_track(self.api.TrackInput(
            name="legacy distance fixture", geometry={"type": "LineString", "coordinates": [[118, 32], [118.005, 32]]},
        ))
        self.connection.execute("UPDATE app.tracks SET distance_m=556.59745 WHERE id=%s", [track_id])
        migration = (PROJECT_ROOT / "services" / "postgis" / "migrations" / "008_geography_distances.sql").read_text(encoding="utf-8")
        self.connection.execute(migration)
        corrected = self.connection.execute("SELECT distance_m,version FROM app.tracks WHERE id=%s", [track_id]).fetchone()
        self.assertGreater(corrected["distance_m"], 470)
        self.assertLess(corrected["distance_m"], 475)
        self.connection.execute(migration)
        repeated = self.connection.execute("SELECT distance_m,version FROM app.tracks WHERE id=%s", [track_id]).fetchone()
        self.assertEqual(repeated, corrected)
        index = self.connection.execute("SELECT 1 FROM pg_indexes WHERE schemaname='app' AND indexname='reference_places_geography_idx'").fetchone()
        self.assertIsNotNone(index)


if __name__ == "__main__":
    unittest.main()
