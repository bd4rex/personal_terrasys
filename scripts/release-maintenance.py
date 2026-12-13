"""Create a release-only, aggregate maintenance snapshot from a running TerraSys host."""

import argparse
import json
import re
import subprocess
import time
from datetime import UTC, datetime
from pathlib import Path
from urllib.parse import urlencode
from urllib.request import ProxyHandler, build_opener

ROOT = Path(__file__).resolve().parents[1]
AREAS = {
    "pearlRiverEstuary": (113, 21.5, 115, 23),
    "taiwanStrait": (117, 22, 123, 26),
    "yangtzeEstuaryAndZhejiang": (120, 29, 124, 33),
    "bohaiAndYellowSea": (117, 34, 126, 42),
    "osloFjord": (10, 59, 11, 60),
}
SERVICES = ("web", "api", "postgis", "martin", "kiwix", "nominatim", "valhalla", "osm-carto")


def collect(base):
    client = build_opener(ProxyHandler({}))

    def read(path):
        with client.open(base.rstrip("/") + "/api/" + path, timeout=55) as response:
            return json.load(response)

    def command(*args):
        return subprocess.check_output(args, cwd=ROOT, text=True, timeout=20).strip()

    health = command("docker", "inspect", "--format", "{{.State.Health.Status}}",
                     *("terrasys-" + name for name in SERVICES)).splitlines()
    packs = read("map-packs")["packs"]
    weather = read("weather")
    maintenance = read("maintenance")
    catalog = next(item for item in read("live/catalog")["layers"] if item["id"] == "vessels")
    if not catalog.get("enabled") or not catalog.get("chinaCoast"):
        raise RuntimeError("This release check requires the coastal AIS deployment.")
    results = {}
    for name, bounds in AREAS.items():
        query = urlencode(dict(zip(("west", "south", "east", "north"), bounds)))
        meta = read("live/vessels?" + query)["properties"]
        ok = meta.get("status") == "ok"
        results[name] = {
            "status": "ok" if ok else "unavailable",
            "vessels": int(meta["count"]) if ok else None,
            "sampledAt": datetime.fromisoformat(meta["fetchedAt"]).astimezone(UTC).isoformat(),
        }
        time.sleep(0.6)

    def pack_summary(pack):
        key = pack["id"]
        if not re.fullmatch(r"[a-z0-9-]{1,64}", key):
            raise ValueError("Unexpected pack identifier")
        job = next((j for j in maintenance["jobs"] if j["resourceId"] == key and j["action"] == "verify"), None)
        return {"id": key, "enabled": bool(pack["enabled"]), "sizeMatches": bool(pack["sizeMatches"]),
                "lastVerificationSucceeded": job["status"] == "succeeded" if job else None}

    # Construct each public field explicitly. Never copy raw payloads, server URLs, logs or job records.
    return {
        "schemaVersion": 1, "checkedAt": datetime.now(UTC).isoformat(timespec="seconds"),
        "testedCommit": command("git", "rev-parse", "HEAD"),
        "servicesHealthy": {name: value == "healthy" for name, value in zip(SERVICES, health, strict=True)},
        "workerOnline": bool(maintenance["worker"]["online"]),
        "mapPacks": [pack_summary(pack) for pack in packs if pack.get("installed")],
        "weather": {
            "source": "Open-Meteo (CC BY 4.0)", "generatedAt": datetime.fromisoformat(weather["generatedAt"]).isoformat(),
            "locations": len(weather["features"]),
            "sevenDayForecasts": sum(len(f["properties"]["forecast"]) == 7 for f in weather["features"]),
        },
        "ais": {
            "credits": ["Open Waters AIS (https://openwaters.io/ais/faq/license/)",
                        "Data: AISHub contributors (https://www.aishub.net/)",
                        "Open Waters AIS volunteer database (ODbL 1.0)", "Kystverket (NLOD)"],
            "maxAgeMinutes": 20, "samples": results,
        },
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-url", default="http://127.0.0.1:8080")
    args = parser.parse_args()
    print(json.dumps(collect(args.base_url), ensure_ascii=True, indent=2))
