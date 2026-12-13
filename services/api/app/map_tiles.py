"""Optional same-origin access to the two public basemaps through an HTTP CONNECT proxy."""

from __future__ import annotations

import json
import os
import re
from http.client import HTTPException as HTTPClientError, HTTPSConnection
from threading import BoundedSemaphore
from urllib.parse import urlsplit

from fastapi import APIRouter, HTTPException, Request, Response


router = APIRouter(prefix="/map-tiles", tags=["basemaps"])
MAP_PROXY = os.getenv("TERRASYS_MAP_PROXY", "").strip()
OSM = "tile.openstreetmap.org"
OPENFREEMAP = "tiles.openfreemap.org"
USER_AGENT = "TerraSys/1.0 (+https://github.com/bd4rex/personal_terrasys)"
TILE_TEMPLATE = re.compile(
    r"https://tiles\.openfreemap\.org/planet/([a-zA-Z0-9_-]{1,64})/\{z\}/\{x\}/\{y\}\.pbf"
)
MAX_BYTES = 4 * 1024 * 1024
SLOTS = BoundedSemaphore(8)


def _connection(host: str) -> HTTPSConnection:
    if not MAP_PROXY:
        raise HTTPException(404, "Map relay is disabled")
    try:
        proxy = urlsplit(MAP_PROXY)
        if (proxy.scheme != "http" or not proxy.hostname or not proxy.port or proxy.username is not None
                or proxy.path not in ("", "/") or proxy.query or proxy.fragment):
            raise ValueError
        connection = HTTPSConnection(proxy.hostname, proxy.port, timeout=5)
    except ValueError:
        raise HTTPException(503, "Invalid map proxy configuration") from None
    # HTTPSConnection verifies the certificate for the tunnel destination.
    connection.set_tunnel(host, 443)
    return connection


def _metadata(body: bytes) -> bytes:
    document = json.loads(body)
    urls = document.get("tiles") if isinstance(document, dict) else None
    if not isinstance(urls, list) or len(urls) != 1 or not isinstance(urls[0], str):
        raise ValueError("Invalid TileJSON")
    match = TILE_TEMPLATE.fullmatch(urls[0])
    if not match:
        raise ValueError("Unexpected OpenFreeMap tile URL")
    # Only expose the fields needed by the local style. Attribution is defined in the catalog.
    result = {key: document[key] for key in ("tilejson", "minzoom", "maxzoom", "bounds", "vector_layers") if key in document}
    result["tiles"] = [f"/api/map-tiles/openfreemap/{match[1]}/{{z}}/{{x}}/{{y}}.pbf"]
    return json.dumps(result, separators=(",", ":")).encode()


def _response_headers(upstream) -> dict[str, str]:
    # nginx caches the response from receipt time. Deduct age already spent at the provider's CDN.
    control = upstream.getheader("Cache-Control", "")
    age = int(upstream.getheader("Age", "0"))
    control = re.sub(r"(?i)\b(max-age|s-maxage)=(\d+)", lambda m: f"{m[1]}={max(0, int(m[2]) - age)}", control)
    headers = {"Cache-Control": control or "no-store"}
    for key in ("ETag", "Last-Modified", "Expires"):
        if value := upstream.getheader(key):
            headers[key] = value
    return headers


def _fetch(request: Request, host: str, path: str, media_type: str) -> Response:
    connection = _connection(host)
    headers = {"User-Agent": USER_AGENT, "Accept-Encoding": "identity"}
    # Preserve the referring site without leaking map coordinates or query parameters.
    referer = request.headers.get("referer", "")
    if match := re.match(r"^https?://[a-zA-Z0-9.:\[\]_-]+(?=/|$)", referer):
        headers["Referer"] = match[0] + "/"
    for key in ("If-None-Match", "If-Modified-Since"):
        if value := request.headers.get(key):
            headers[key] = value
    if not SLOTS.acquire(timeout=2):
        raise HTTPException(503, "Map relay busy")
    try:
        connection.request("GET", path, headers=headers)
        with connection.getresponse() as upstream:
            if upstream.status == 304:
                return Response(status_code=304, headers=_response_headers(upstream))
            if upstream.status != 200:
                raise HTTPException(502, f"Map provider returned HTTP {upstream.status}")
            body = upstream.read(MAX_BYTES + 1)
            if not body or len(body) > MAX_BYTES or upstream.getheader("Content-Encoding", "identity") != "identity":
                raise ValueError("Unexpected tile payload")
            content_type = upstream.headers.get_content_type()
            if media_type == "application/json":
                body = _metadata(body)
            elif media_type == "image/png":
                if content_type != media_type or not body.startswith(b"\x89PNG\r\n\x1a\n"):
                    raise ValueError("Invalid PNG")
            elif content_type not in (media_type, "application/x-protobuf", "application/octet-stream"):
                raise ValueError("Invalid vector tile")
            return Response(content=body, media_type=media_type, headers=_response_headers(upstream))
    except (HTTPClientError, OSError, ValueError):
        raise HTTPException(502, "Map provider unavailable or returned invalid data") from None
    finally:
        connection.close()
        SLOTS.release()


def _check_coordinates(z: int, x: int, y: int, maximum: int) -> None:
    if not (0 <= z <= maximum and 0 <= x < 2**z and 0 <= y < 2**z):
        raise HTTPException(404, "Invalid tile coordinates")


@router.get("/osm/{z:int}/{x:int}/{y:int}.png")
def osm_tile(request: Request, z: int, x: int, y: int) -> Response:
    _check_coordinates(z, x, y, 19)
    return _fetch(request, OSM, f"/{z}/{x}/{y}.png", "image/png")


@router.get("/openfreemap/planet")
def openfreemap_metadata(request: Request) -> Response:
    return _fetch(request, OPENFREEMAP, "/planet", "application/json")


@router.get("/openfreemap/{revision}/{z:int}/{x:int}/{y:int}.pbf")
def openfreemap_tile(request: Request, revision: str, z: int, x: int, y: int) -> Response:
    if not re.fullmatch(r"[a-zA-Z0-9_-]{1,64}", revision):
        raise HTTPException(404, "Invalid tile revision")
    _check_coordinates(z, x, y, 14)
    return _fetch(request, OPENFREEMAP, f"/planet/{revision}/{z}/{x}/{y}.pbf", "application/vnd.mapbox-vector-tile")
