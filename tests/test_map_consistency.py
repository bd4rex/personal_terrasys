"""Map API and worker boundaries. Every file is in an isolated test root."""

import os
import subprocess
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Barrier
from unittest.mock import MagicMock, patch

from fastapi.testclient import TestClient

from test_backend_reliability import IsolatedApiModule


class MapConsistencyTests(IsolatedApiModule):
    def setUp(self):
        api = self.api
        root = Path(self.directory.name) / self._testMethodName
        self.catalog = {"datasets": [
            {"id": name, "name": name, "kind": "province", "url": f"/tiles/{name}.pmtiles",
             "manifestUrl": f"/tiles/{name}.manifest.json", "bounds": [1, 1, 2, 2], "members": []}
            for name in ("first", "second")
        ]}
        self.enterContext(patch.multiple(api, **{
            key: root / key for key, value in vars(api).items()
            if key.endswith(("_ROOT", "_PATH")) and isinstance(value, Path)
        }))
        self.enterContext(patch.object(api, "map_catalog", return_value=self.catalog))
        self.online = self.enterContext(patch.object(api, "upstream_available", return_value=True))
        self.enterContext(patch.object(api, "schedule_resource_inventory_refresh", return_value=False))
        pool = self.enterContext(patch.object(api, "pool", MagicMock()))
        pool.connection.return_value.__enter__.return_value.execute.return_value.fetchone.return_value = {
            "bytes": 1, "places": 0, "tracks": 0, "media": 0}
        api.MEDIA_ROOT.mkdir(parents=True)
        for name in ("first", "second"):
            api.write_json_file(api.MAP_PACK_ROOT / f"{name}.manifest.json", {
                "product": {"bytes": 12}, "details": {"bytes": 14, "file": f"{name}.details.pmtiles"},
                "source": {"sha256": "b" * 64}})
            (api.MAP_PACK_ROOT / f"{name}.pmtiles").write_bytes(b"PMTiles-base")
            (api.MAP_PACK_ROOT / f"{name}.details.pmtiles").write_bytes(b"PMTiles-detail")
        self.client = TestClient(api.app)
        self.addCleanup(self.client.close)

    def activate(self, name, enabled):
        return self.client.put(f"/map-packs/{name}/activation", json={"enabled": enabled})

    def remove(self, name):
        return self.client.post("/maintenance/jobs", json={"resourceId": name, "action": "remove", "confirmToken": name})

    def test_concurrent_deactivation_preserves_one_enabled_region(self):
        start = Barrier(2)

        def disable(name):
            start.wait(timeout=5)
            return self.activate(name, False).status_code

        with ThreadPoolExecutor(2) as executor:
            self.assertEqual(sorted(executor.map(disable, ("first", "second"))), [200, 409])
        remaining = [p["id"] for p in self.api.installed_map_pack_states(self.catalog) if p["enabled"]]
        self.assertEqual(len(remaining), 1)
        self.assertEqual(self.remove(remaining[0]).status_code, 409)

    def test_pending_removal_does_not_count_as_an_enabled_sibling(self):
        self.assertEqual(self.remove("first").status_code, 202)
        self.assertEqual(self.activate("second", False).status_code, 409)
        self.assertEqual(self.remove("second").status_code, 409)

    def test_worker_scope_lock_blocks_activation_until_released(self):
        api = self.api
        api.MAINTENANCE_ROOT = Path(self.directory.name) / self._testMethodName / "data" / "maintenance"
        driver = """
            $ErrorActionPreference='Stop'
            . (Join-Path $env:MAP_TEST_REPO 'scripts/map-version-utils.ps1')
            $lease=Enter-TerraSysMapScope $env:MAP_TEST_ROOT
            try {
              [Console]::WriteLine('locked')
              [Console]::In.ReadLine() | Out-Null
            } finally { $lease.Dispose() }
        """
        with subprocess.Popen(
            ["pwsh", "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", driver],
            env={**os.environ, "MAP_TEST_ROOT": str(api.MAINTENANCE_ROOT.parent.parent),
                 "MAP_TEST_REPO": str(Path(__file__).resolve().parents[1])},
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
        ) as worker:
            try:
                self.assertEqual(worker.stdout.readline().strip(), "locked")
                self.assertEqual(self.activate("first", False).status_code, 409)
                self.assertFalse(api.MAP_PACK_STATE_PATH.exists())
            finally:
                worker.communicate(input="\n", timeout=10)
        self.assertEqual(self.activate("first", False).status_code, 200)

    def test_running_derivatives_get_one_successor_for_all_scope_changes(self):
        api = self.api
        resources = {"weather", "terrain", "nautical"}
        for name in resources:
            api.write_json_file(api.MAINTENANCE_ROOT / "jobs" / f"{name}.json",
                                {"id": name, "resourceId": name, "action": "update", "status": "running"})
        self.assertEqual(set(self.activate("first", False).json()["queuedDerivatives"]), resources)
        self.assertEqual(self.activate("first", True).json()["queuedDerivatives"], [])
        self.assertEqual(sorted(job["resourceId"] for job in api.maintenance_jobs() if job["status"] == "queued"),
                         sorted(resources))

    def test_retry_only_completes_derivatives_of_the_same_publication(self):
        api = self.api
        expected = api.sha256_file(api.MAP_PACK_ROOT / "first.manifest.json")
        failed = {"id": "original", "operation": "region-pack", "resourceId": "first",
                  "action": "build", "status": "failed", "mapCommitted": True,
                  "preferenceReset": True, "publishedManifestSha256": expected}
        api.write_json_file(api.MAINTENANCE_ROOT / "jobs" / "original.json", failed)
        with patch.object(api, "maintenance_worker_state", return_value={"online": True, "schemaVersion": 5}):
            retry = self.client.post("/maintenance/jobs/original/retry")
            self.assertEqual(retry.status_code, 202)
            job = retry.json()
            self.assertTrue(job["followUpOnly"] and job["preferenceReset"])
            self.assertEqual(job["followUpOriginId"], "original")
            self.assertEqual(job["publishedManifestSha256"], expected)
            api.write_json_file(api.MAP_PACK_ROOT / "first.manifest.json", {"name": "changed"})
            self.assertEqual(self.client.post("/maintenance/jobs/original/retry").status_code, 409)

    def test_carto_uses_enabled_matching_online_inputs_even_with_cached_inventory(self):
        api = self.api
        api.write_json_file(api.OSM_CARTO_MANIFEST_PATH, {"source": {
            "regions": ["first", "second"], "inputs": [
                {"id": "first", "sha256": "a" * 64}, {"id": "second", "sha256": "B" * 64}]}})

        def check(expected):
            self.assertEqual(self.client.get("/map-packs").json()["osmCartoPackIds"], expected)
            self.assertEqual(self.client.get("/resources?cached=true").json()["osmCartoPackIds"], expected)

        check(["second"])
        self.assertEqual(api.build_resource_inventory(False)["osmCartoPackIds"], ["second"])
        self.online.return_value = False
        check([])
        self.online.return_value = True
        check(["second"])
        self.assertEqual(self.activate("second", False).status_code, 200)
        check([])
        self.assertEqual(self.activate("second", True).status_code, 200)
        api.write_json_file(api.OSM_CARTO_MANIFEST_PATH, {"source": {"regions": ["first", "second"]}})
        check([])
        self.assertEqual(api.build_resource_inventory(False)["osmCartoPackIds"], [])
