from __future__ import annotations

import json
import sys
import unittest
from email.message import Message
from pathlib import Path
from unittest.mock import MagicMock, patch

from fastapi import FastAPI
from fastapi.testclient import TestClient

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "services" / "api"))
from app import map_tiles


class MapTileTests(unittest.TestCase):
    def setUp(self):
        app = FastAPI()
        app.include_router(map_tiles.router)
        self.client = TestClient(app)
        self.addCleanup(self.client.close)
        self.enterContext(patch.object(map_tiles, "MAP_PROXY", "http://proxy.test:7890"))
        self.connect = self.enterContext(patch.object(map_tiles, "HTTPSConnection"))
        self.connection = self.connect.return_value

    def upstream(self, body, content_type, status=200):
        response = MagicMock(status=status)
        response.headers = Message()
        response.headers["Content-Type"] = content_type
        response.getheader.side_effect = response.headers.get
        response.read.return_value = body
        self.connection.getresponse.return_value.__enter__.return_value = response
        return response

    def test_osm_tunnel_cache_and_header_scope(self):
        png = b"\x89PNG\r\n\x1a\n"
        upstream = self.upstream(png, "image/png")
        upstream.headers["Cache-Control"] = "public, max-age=120"
        upstream.headers["Age"] = "35"
        upstream.headers["ETag"] = '"osm"'
        result = self.client.get("/map-tiles/osm/3/7/3.png?unused=1", headers={
            "Authorization": "Bearer private", "Cookie": "private=1",
            "Referer": "https://map.test:8080/?lon=123&lat=45", "Cache-Control": "no-cache",
        })
        self.assertEqual(result.content, png)
        self.assertEqual(result.headers["cache-control"], "public, max-age=85")
        self.assertEqual(result.headers["etag"], '"osm"')
        self.connect.assert_called_once_with("proxy.test", 7890, timeout=5)
        self.connection.set_tunnel.assert_called_once_with("tile.openstreetmap.org", 443)
        self.connection.request.assert_called_once_with("GET", "/3/7/3.png", headers={
            "User-Agent": map_tiles.USER_AGENT, "Accept-Encoding": "identity", "Referer": "https://map.test:8080/",
        })
        self.connection.close.assert_called_once()

    def test_tilejson_and_vector_share_the_configured_relay(self):
        template = "https://tiles.openfreemap.org/planet/20261122_pt/{z}/{x}/{y}.pbf"
        document = {"tiles": [template], "tilejson": "3.0.0", "maxzoom": 14, "attribution": "<unsafe>"}
        self.upstream(json.dumps(document).encode(), "application/json")
        metadata = self.client.get("/map-tiles/openfreemap/planet").json()
        self.assertEqual(metadata["tiles"], ["/api/map-tiles/openfreemap/20261122_pt/{z}/{x}/{y}.pbf"])
        self.assertNotIn("attribution", metadata)
        self.assertEqual(metadata["maxzoom"], 14)
        self.upstream(b"\x1a\x02ab", "application/x-protobuf")
        result = self.client.get("/map-tiles/openfreemap/20261122_pt/3/7/3.pbf")
        self.assertEqual(result.status_code, 200)
        self.assertEqual(result.headers["content-type"], "application/vnd.mapbox-vector-tile")
        self.connection.set_tunnel.assert_called_with("tiles.openfreemap.org", 443)
        self.assertEqual(self.connection.request.call_args.args, ("GET", "/planet/20261122_pt/3/7/3.pbf"))

    def test_disabled_or_misconfigured_never_connects(self):
        for proxy, status in [("", 404), ("https://proxy.test:123", 503), ("http://user:pw@proxy.test:1", 503),
                              ("http://proxy.test:0", 503), ("http://proxy.test:123/other", 503)]:
            with self.subTest(proxy=proxy), patch.object(map_tiles, "MAP_PROXY", proxy):
                self.assertEqual(self.client.get("/map-tiles/osm/0/0/0.png").status_code, status)
        self.connect.assert_not_called()

    def test_only_supported_zoom_coordinates_and_revisions(self):
        for path in ["osm/3/8/3.png", "osm/4/5/16.png", "osm/20/0/0.png", "osm/2/-1/0.png",
                     "openfreemap/bad.host/3/7/3.pbf", "openfreemap/rev/15/0/0.pbf", "other/0/0/0.png"]:
            with self.subTest(path=path):
                self.assertEqual(self.client.get("/map-tiles/" + path).status_code, 404)
        self.connect.assert_not_called()

    def test_unexpected_responses_are_not_relayed(self):
        for path, body, mime, status in [
            ("openfreemap/planet", b'{"tiles":["https://other.test/planet/x/{z}/{x}/{y}.pbf"]}', "application/json", 200),
            ("openfreemap/planet", b'{"tiles":[]}', "application/json", 200),
            ("openfreemap/test/0/0/0.pbf", b"<html>", "text/html", 200),
            ("osm/0/0/0.png", b"<html>", "image/png", 200),
            ("osm/0/0/0.png", b"x" * (map_tiles.MAX_BYTES + 1), "image/png", 200),
            ("osm/0/0/0.png", b"redirect", "text/html", 302),
        ]:
            with self.subTest(path=path, mime=mime, status=status):
                self.upstream(body, mime, status)
                self.assertEqual(self.client.get("/map-tiles/" + path).status_code, 502)

    def test_timeout_is_bounded_and_revalidation_is_preserved(self):
        self.connection.request.side_effect = TimeoutError("private connection details")
        result = self.client.get("/map-tiles/osm/0/0/0.png")
        self.assertEqual(result.status_code, 502)
        self.assertNotIn("private", result.text)
        self.connection.request.side_effect = None
        self.upstream(b"", "image/png", 304)
        result = self.client.get("/map-tiles/osm/0/0/0.png", headers={"If-None-Match": '"osm"'})
        self.assertEqual(result.status_code, 304)
        self.assertEqual(self.connection.request.call_args.kwargs["headers"]["If-None-Match"], '"osm"')
