"""Personal map display for the China coast using Open Waters' anonymous snapshot API."""

from __future__ import annotations

import base64
import math
from datetime import UTC, datetime
from io import BytesIO
from typing import Any
from urllib.parse import urlencode

from PIL import Image, ImageDraw


ENDPOINT = "https://ais.openwaters.io/v1/vessels"
LICENSE = "https://openwaters.io/ais/faq/license/"
COAST = (106, 17, 127, 42)
POSITION_TYPES = {"PositionReport", "StandardClassBPositionReport", "ExtendedClassBPositionReport", "LongRangeAisBroadcastMessage"}
Bounds = tuple[float, float, float, float]


def intersect(bounds: Bounds) -> Bounds | None:
    west, south, east, north = bounds
    left, bottom, right, top = COAST
    if west > east:
        return intersect((west, south, 180, north)) or intersect((-180, south, east, north))
    result = max(west, left), max(south, bottom), min(east, right), min(north, top)
    return result if result[0] < result[2] and result[1] < result[3] else None


def snapshot_url(bounds: Bounds) -> str | None:
    west, south, east, north = bounds
    # Share nearby views without splitting requests to work around the anonymous area cap.
    left, bottom = math.floor(west * 4) / 4, math.floor(south * 4) / 4
    right, top = math.ceil(east * 4) / 4, math.ceil(north * 4) / 4
    if (right - left) * (top - bottom) > 100:
        return None
    return ENDPOINT + "?" + urlencode({
        "bbox": f"{bottom:g},{left:g},{top:g},{right:g}",
        "max_age": "20m", "max_age_moving": "20m", "kind": "vessel",
    })


def _number(value: Any, upper: float) -> float | None:
    if isinstance(value, (float, int)) and not isinstance(value, bool) and 0 <= value < upper:
        return float(value)
    return None


def positions(payload: dict, bounds: Bounds, now: datetime) -> list[dict]:
    if not isinstance(payload, dict) or payload.get("type") != "FeatureCollection" or not isinstance(payload.get("features"), list):
        raise ValueError("Invalid Open Waters snapshot")
    west, south, east, north = bounds
    latest = {}
    for item in payload["features"]:
        if not isinstance(item, dict):
            continue
        geometry, fields = item.get("geometry"), item.get("properties")
        if not isinstance(geometry, dict) or geometry.get("type") != "Point" or not isinstance(fields, dict):
            continue
        source = fields.get("source")
        if not isinstance(source, str) or source.partition(":")[0] not in {"station", "udp", "aishub"}:
            continue
        if fields.get("kind") != "vessel" or str(fields.get("msg_type")) not in POSITION_TYPES:
            continue
        point, mmsi = geometry.get("coordinates"), fields.get("mmsi")
        if not isinstance(point, list) or len(point) < 2 or not isinstance(mmsi, int) or not 100_000_000 <= mmsi <= 999_999_999:
            continue
        lon, lat = _number(point[0], 181), _number(point[1], 91)
        if lon is None or lat is None or not (west <= lon <= east and south <= lat <= north):
            continue
        try:
            seen = datetime.fromisoformat(str(fields.get("seen")))
            if not seen.tzinfo or not -300 <= (now - seen).total_seconds() <= 1200:
                continue
        except (ValueError, OverflowError):
            continue
        if mmsi in latest and seen <= latest[mmsi]["seen"]:
            continue
        latest[mmsi] = {
            "source": source, "seen": seen.astimezone(UTC), "lon": lon, "lat": lat, "mmsi": mmsi,
            "course": _number(fields.get("cog"), 360), "speed": _number(fields.get("sog"), 102.3),
            "name": str(fields.get("name") or "")[:100],
        }
    return sorted(latest.values(), key=lambda p: p["seen"], reverse=True)


def display_image(ships: list[dict], bounds: Bounds) -> dict:
    """Render credited AISHub reports as an image, never a downloadable position feed."""
    west, south, east, north = bounds
    def mercator(lat: float) -> float:
        return math.degrees(math.asinh(math.tan(math.radians(lat))))

    top, bottom = mercator(north), mercator(south)
    scale = 1280 / max(east - west, top - bottom)
    width, height = max(1, round((east - west) * scale)), max(1, round((top - bottom) * scale))
    image = Image.new("RGBA", (width, height))
    draw = ImageDraw.Draw(image)
    for ship in reversed(ships):
        x = (ship["lon"] - west) * scale
        y = (top - mercator(ship["lat"])) * scale
        if ship["course"] is None:
            draw.ellipse((x-4, y-4, x+4, y+4), fill="#0891b2", outline="white")
        else:
            angle = math.radians(ship["course"])
            c, s = math.cos(angle), math.sin(angle)
            draw.polygon([(x + a*c - b*s, y + a*s + b*c) for a, b in [(0, -8), (5, 6), (0, 4), (-5, 6)]],
                         fill="#0891b2", outline="white")
    output = BytesIO()
    image.save(output, format="PNG")
    return {
        "coordinates": [[west, north], [east, north], [east, south], [west, south]],
        "url": "data:image/png;base64," + base64.b64encode(output.getvalue()).decode("ascii"),
    }
