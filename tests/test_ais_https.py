from __future__ import annotations

import base64
import json
import sys
import tempfile
import unittest
from datetime import UTC, datetime, timedelta
from io import BytesIO
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, urlsplit
from unittest.mock import MagicMock, patch

from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "services" / "api"))
from app.live_layers import AIS_HTTPS_URL, LiveLayerService, ais_request  # noqa: E402
from app import coastal_ais


class AisHttpsTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        environment = patch.dict("os.environ", {
            "AIS_TRANSPORT": "https", "AIS_TCP_ENABLED": "false",
            "TERRASYS_AIS_PROXY": "", "AIS_CHINA_COAST": "false",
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

    def coastal_report(self, mmsi=413123456, source="station:test", age=90, lon=114.3, **fields):
        return {
            "geometry": {"type": "Point", "coordinates": [lon, 22.3]},
            "properties": {
                "mmsi": mmsi, "kind": "vessel", "source": source, "msg_type": "PositionReport",
                "seen": (self.now - timedelta(seconds=age)).isoformat(), "cog": 90, "sog": 8.5, **fields,
            },
        }

    def test_open_waters_viewport_limits_credits_and_display_only_data(self):
        self.service.china_coast = True
        payload = {"type": "FeatureCollection", "features": [
            self.coastal_report(lon=114.25, age=1195), self.coastal_report(age=1170),
            self.coastal_report(413777777, "aishub:private", name="HIDDEN NAME", age=20),
            self.coastal_report(413777778, "aisstream"), self.coastal_report(413777779, "unknown"),
            self.coastal_report(413777780, kind="gear"), self.coastal_report(413777781, age=1201),
            self.coastal_report(413777782, lon=114.99), self.coastal_report(413777783, age=-301),
            self.coastal_report(413777784, msg_type="ShipStaticData"), self.coastal_report(413777785, seen="bad"),
            self.coastal_report(413777786, seen="2026-12-11T14:49:30"), self.coastal_report(1),
            {"geometry": None}, None,
        ]}
        with patch("app.live_layers.ais_request", return_value=payload) as fetch:
            result = self.request((113.1, 21.15, 114.95, 22.95))
            limited = self.request((113.11, 21.14, 114.90, 22.97), limit=1)
            self.clock.return_value = self.now + timedelta(seconds=45)
            later = self.request((113.1, 21.15, 114.95, 22.95))
        self.assertEqual(fetch.call_count, 1)
        url = urlsplit(fetch.call_args.args[0])
        self.assertEqual(url.hostname, "ais.openwaters.io")
        self.assertEqual(parse_qs(url.query), {
            "bbox": ["21,113,23,115"], "max_age": ["20m"], "max_age_moving": ["20m"], "kind": ["vessel"]})
        meta = result["properties"]
        self.assertEqual((meta["count"], meta["displayOnlyCount"], len(result["features"])), (2, 1, 1))
        self.assertEqual(result["features"][0]["geometry"]["coordinates"], [114.3, 22.3])
        self.assertEqual(result["features"][0]["properties"]["source"], "station:test")
        self.assertIn("ODbL", result["features"][0]["properties"]["license"])
        self.assertNotIn("413777777", json.dumps(result))
        self.assertNotIn("HIDDEN NAME", json.dumps(result))
        image = Image.open(BytesIO(base64.b64decode(meta["displayImage"]["url"].split(",")[1])))
        self.assertEqual(image.format, "PNG")
        self.assertTrue(image.getbbox())
        self.assertLessEqual(max(image.size), 1280)
        self.assertEqual(limited["properties"]["count"], 1)
        self.assertEqual(limited["features"], [])
        self.assertEqual(later["properties"]["count"], 1)
        vessel = next(item for item in self.service.runtime_status()["layers"] if item["id"] == "vessels")
        self.assertEqual(vessel["stream"]["provider"], "Open Waters AIS")
        self.assertEqual(vessel["objectCount"], 1)

    def test_oversized_area_and_disabled_layer_never_contact_open_waters(self):
        self.service.china_coast = True
        with patch("app.live_layers.ais_request") as fetch:
            self.assertEqual(self.request((98, 10, 130, 50))["properties"]["status"], "zoom-in")
            self.service.update_setting("vessels", enabled=False)
            self.assertEqual(self.request((113, 22, 115, 23))["properties"]["status"], "disabled")
            fetch.assert_not_called()
        self.assertIsNone(coastal_ais.intersect((170, 10, -170, 45)))
        self.assertIsNone(coastal_ais.snapshot_url((110, 18, 120.1, 28)))

    def test_norway_still_uses_its_own_source(self):
        self.service.china_coast = True
        self.service.ais_proxy = "http://proxy.test:7890"
        with patch("app.live_layers.ais_request", return_value={"type": "FeatureCollection", "features": [self.feature()]}) as fetch:
            self.assertEqual(self.request()["properties"]["count"], 1)
            fetch.assert_called_once_with(AIS_HTTPS_URL, self.service.ais_proxy, timeout=30)
        self.assertNotIn("proxy.test", json.dumps(self.service.catalog()))

    def test_rate_limit_backoff_disallows_immediate_new_queries(self):
        self.service.china_coast = True
        err = HTTPError("https://ais.openwaters.io", 429, "Too Many Requests", {"Retry-After": "90"}, None)
        with patch("app.live_layers.ais_request", side_effect=err) as fetch:
            self.assertEqual(self.request((113, 22, 115, 23))["properties"]["status"], "unavailable")
            self.assertEqual(self.request((119, 23, 121, 24))["properties"]["status"], "unavailable")
            self.assertEqual(fetch.call_count, 1)

    def test_ais_http_proxy_uses_only_connection_failure_fallback(self):
        proxy = "http://proxy.test:7890"
        opener = MagicMock()
        opener.open.return_value.__enter__.return_value.read.return_value = b'{"ok":true}'
        with patch("app.live_layers.build_opener", return_value=opener), patch("app.live_layers.json_request") as direct:
            self.assertEqual(ais_request(AIS_HTTPS_URL, proxy, 30), {"ok": True})
            opener.open.side_effect = HTTPError(AIS_HTTPS_URL, 429, "quota", {}, None)
            with self.assertRaises(HTTPError):
                ais_request(AIS_HTTPS_URL, proxy, 30)
            direct.assert_not_called()
            opener.open.side_effect = URLError("offline")
            ais_request(AIS_HTTPS_URL, proxy, 30)
            direct.assert_called_once_with(AIS_HTTPS_URL, timeout=30)
            with self.assertRaises(ValueError):
                ais_request(AIS_HTTPS_URL, "http://secret@proxy.test:7890", 30)


if __name__ == "__main__":
    unittest.main()
