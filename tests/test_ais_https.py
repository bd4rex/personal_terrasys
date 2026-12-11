from __future__ import annotations

import sys
import tempfile
import unittest
from datetime import UTC, datetime, timedelta
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "services" / "api"))
from app.live_layers import AIS_HTTPS_URL, LiveLayerService  # noqa: E402


class AisHttpsTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        environment = patch.dict("os.environ", {
            "AIS_TRANSPORT": "https", "AIS_TCP_ENABLED": "false",
            "LIVE_LAYER_SETTINGS_PATH": str(Path(self.directory.name) / "settings.json"),
        })
        environment.start()
        self.addCleanup(environment.stop)
        self.now = datetime(2026, 12, 11, 14, 50, tzinfo=UTC)
        clock = patch("app.live_layers.utc_now", return_value=self.now)
        self.clock = clock.start()
        self.addCleanup(clock.stop)
        self.service = LiveLayerService()

    def feature(self, mmsi=258478000, *, age=30, coordinates=None):
        return {
            "type": "Feature",
            "geometry": {"type": "LineString", "coordinates": coordinates or [[14, 68], [15, 69]]},
            "properties": {
                "mmsi": mmsi, "ship_name": " TEST VESSEL ", "speed": 12.5, "cog": 45,
                "true_heading": 511, "ship_type": 70, "status": 0,
                "date_time_utc": (self.now - timedelta(seconds=age)).replace(tzinfo=None).isoformat(),
            },
        }

    def request(self, bounds=(-30, 45, 50, 85), limit=100):
        return self.service.safe("vessels", lambda: self.service.vessels(bounds, limit))

    def test_latest_track_endpoint_is_normalized_and_attributed(self):
        with patch("app.live_layers.json_request", return_value={"type": "FeatureCollection", "features": [self.feature()]}) as upstream, patch.object(self.service.ais, "start") as tcp:
            result = self.request((14.5, 68.5, 16, 70))
        upstream.assert_called_once_with(AIS_HTTPS_URL, timeout=30)
        tcp.assert_not_called()
        feature = result["features"][0]
        self.assertEqual(feature["geometry"], {"type": "Point", "coordinates": [15.0, 69.0]})
        self.assertEqual(feature["properties"]["title"], "TEST VESSEL")
        self.assertEqual(feature["properties"]["observedAt"], "2026-12-11T14:49:30Z")
        self.assertEqual(feature["properties"]["speedKnots"], 12.5)
        self.assertIsNone(feature["properties"]["heading"])
        self.assertIn("NLOD", feature["properties"]["license"])
        self.assertEqual(result["properties"]["transport"], "https")

    def test_snapshot_is_shared_across_viewports_and_limited_after_filtering(self):
        payload = {"type": "FeatureCollection", "features": [self.feature(), self.feature(257151420, age=10)]}
        with patch("app.live_layers.json_request", return_value=payload) as upstream:
            visible = self.request(limit=1)
            outside = self.request((110, 20, 125, 40))
        self.assertEqual(upstream.call_count, 1)
        self.assertEqual(visible["features"][0]["properties"]["mmsi"], 257151420)
        self.assertEqual(outside["features"], [])
        self.assertEqual(visible["properties"]["fetchedAt"], outside["properties"]["fetchedAt"])

    def test_invalid_stale_future_and_empty_positions_are_excluded(self):
        empty = self.feature(257151423)
        empty["geometry"]["coordinates"] = []
        missing_time = self.feature(257151424)
        missing_time["properties"].pop("date_time_utc")
        payload = {"type": "FeatureCollection", "features": [
            self.feature(), self.feature(257151421, age=1201), self.feature(257151422, age=-301),
            self.feature(257151425, coordinates=[[500, 70]]), self.feature(1), empty, missing_time, None,
        ]}
        with patch("app.live_layers.json_request", return_value=payload):
            result = self.request()
        self.assertEqual(len(result["features"]), 1)

    def test_duplicate_vessel_keeps_newest_observation(self):
        old = self.feature(age=600, coordinates=[[10, 60]])
        new = self.feature(age=10, coordinates=[[11, 61]])
        with patch("app.live_layers.json_request", return_value={"type": "FeatureCollection", "features": [new, old]}):
            result = self.request()
        self.assertEqual(len(result["features"]), 1)
        self.assertEqual(result["features"][0]["geometry"]["coordinates"], [11, 61])

    def test_disabled_https_source_does_not_fetch_or_start_tcp(self):
        self.service.update_setting("vessels", enabled=False)
        with patch("app.live_layers.json_request") as upstream, patch.object(self.service.ais, "start") as tcp:
            self.assertEqual(self.request()["properties"]["status"], "disabled")
            self.assertEqual(self.service.vessels((-30, 45, 50, 85), 10)["properties"]["status"], "disabled")
        upstream.assert_not_called()
        tcp.assert_not_called()
        vessel = next(item for item in self.service.runtime_status()["layers"] if item["id"] == "vessels")
        self.assertEqual(vessel["status"], "disabled")

    def test_runtime_reports_https_success_error_and_expiry(self):
        with patch("app.live_layers.json_request", return_value={"type": "FeatureCollection", "features": [self.feature()]}):
            self.request()
        vessel = next(item for item in self.service.runtime_status()["layers"] if item["id"] == "vessels")
        self.assertEqual(vessel["status"], "ready")
        self.assertEqual(vessel["stream"]["transport"], "https")
        self.assertFalse(vessel["stream"]["connected"])
        self.assertEqual(vessel["stream"]["receivedCount"], 1)
        self.clock.return_value = self.now + timedelta(seconds=121)
        vessel = next(item for item in self.service.runtime_status()["layers"] if item["id"] == "vessels")
        self.assertEqual(vessel["status"], "idle")
        self.service.safe("vessels", lambda: (_ for _ in ()).throw(TimeoutError("upstream timed out")))
        vessel = next(item for item in self.service.runtime_status()["layers"] if item["id"] == "vessels")
        self.assertEqual(vessel["status"], "unavailable")
        self.assertIn("upstream timed out", vessel["lastError"])

    def test_https_catalog_enforces_snapshot_refresh_interval(self):
        layer = next(item for item in self.service.catalog()["layers"] if item["id"] == "vessels")
        self.assertEqual(layer["refreshSeconds"], 60)
        self.assertIn("HTTPS", layer["source"])
        with self.assertRaises(ValueError):
            self.service.update_setting("vessels", refresh_seconds=8)
        self.assertEqual(self.service.update_setting("vessels", refresh_seconds=120)["refreshSeconds"], 120)

    def test_malformed_upstream_is_unavailable_not_ready_empty(self):
        with patch("app.live_layers.json_request", return_value={"success": False}):
            self.assertEqual(self.request()["properties"]["status"], "unavailable")


if __name__ == "__main__":
    unittest.main()
