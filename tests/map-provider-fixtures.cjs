const liveProviders = process.env.TERRASYS_LIVE_MAP_PROVIDERS === "1";
const osmTile = /^https:\/\/tile\.openstreetmap\.org\/\d+\/\d+\/\d+\.png$/;

// Capture the real map before the app constructs it. The smoke tests query rendered features.
function captureMap() {
  Object.defineProperty(window, "maplibregl", {
    configurable: true,
    set(value) {
      const MapLibreMap = value.Map;
      value.Map = class TestMap extends MapLibreMap {
        constructor(...args) {
          super(...args);
          window.__terrasysMapInstance = this;
        }
      };
      Object.defineProperty(window, "maplibregl", { configurable: true, writable: true, value });
    }
  });
}

// MapLibre requests TileJSON even for a hidden source. Use real local vector tiles
// so a resize/reload or a slow public provider cannot race the offline checks.
async function routeVectorMetadata(page, baseUrl) {
  if (liveProviders) return;
  const overview = new URL("/assets/overview/world-overview.pmtiles", baseUrl);
  await page.route("https://tiles.openfreemap.org/planet", (route) => route.fulfill({
    headers: { "access-control-allow-origin": "*" },
    json: { tilejson: "3.0.0", minzoom: 0, maxzoom: 7, tiles: [`pmtiles://${overview}/{z}/{x}/{y}`] }
  }));
}

async function routeRasterTiles(page, baseUrl) {
  if (liveProviders) return;
  // A single known Carto PNG is enough to exercise source selection and decoding.
  const tile = await page.request.get(new URL("/osm-carto/tile/16/54394/26600.png", baseUrl).href);
  if (!tile.ok() || tile.headers()["content-type"] !== "image/png") {
    throw new Error(`Local Carto fixture failed (HTTP ${tile.status()}).`);
  }
  const body = await tile.body();
  await page.route(osmTile, (route) => route.fulfill({
    headers: { "access-control-allow-origin": "*" }, contentType: "image/png", body
  }));
}

module.exports = { captureMap, liveProviders, osmTile, routeRasterTiles, routeVectorMetadata };
