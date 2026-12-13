const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

// Exercise the shipped functions with controlled requests, clocks and map/DOM adapters.
// No HTTP requests, installed map data, browser or maintenance worker are needed.
const appSource = fs.readFileSync(path.join(__dirname, "../web/src/app.js"), "utf8");
const liveSource = fs.readFileSync(path.join(__dirname, "../web/src/live-layers.js"), "utf8");
const informationSource = fs.readFileSync(path.join(__dirname, "../web/src/information-layers.js"), "utf8");
const noop = () => {};
const collection = (id) => ({ type: "FeatureCollection", features: [{ id }], properties: { status: "ok" } });
const deferred = () => {
  let resolve;
  let reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
};
const flush = async () => { for (let index = 0; index < 6; index += 1) await Promise.resolve(); };

function appFunction(name) {
  const start = appSource.search(new RegExp(`^(?:async )?function ${name}\\(`, "m"));
  assert.notEqual(start, -1, `Missing app function ${name}`);
  const remainder = appSource.slice(start);
  const next = remainder.slice(1).search(/\n(?:async )?function \w+\(/);
  return next < 0 ? remainder : remainder.slice(0, next + 1);
}

function loadFunctions(context, names) {
  vm.runInContext(names.map(appFunction).join("\n"), context);
}

test("map workers resolve relay URLs on the current origin and leave other protocols intact", () => {
  const context = vm.createContext({ window: { location: { origin: "http://map.test:8080" } } });
  loadFunctions(context, ["mapRequest"]);
  const path = "/api/map-tiles/openfreemap/rev/3/7/3.pbf";
  assert.equal(context.mapRequest(path).url, "http://map.test:8080" + path);
  for (const url of ["pmtiles://http://map.test/world.pmtiles", "/api/weather", "https://tiles.openfreemap.org/planet"]) {
    assert.equal(context.mapRequest(url).url, url);
  }
});

test("Carto releases tile connections during online loading and returns when the providers fail", () => {
  const visibility = [];
  const state = { onlineMapEnabled: true, map: {
    getLayer: () => true,
    setLayoutProperty: (id, key, value) => visibility.push(value)
  } };
  const context = vm.createContext({ state, osmCartoPackInViewport: () => true });
  loadFunctions(context, ["syncCartoVisibility"]);
  for (const status of ["loading", "ready", "fallback-loading", "fallback", "degraded"]) {
    state.onlineMapStatus = status;
    context.syncCartoVisibility();
  }
  state.onlineMapEnabled = false;
  state.onlineMapStatus = "idle";
  context.syncCartoVisibility();
  assert.deepEqual(visibility, ["none", "none", "none", "none", "visible", "visible"]);
});

test("an online map needs a successful tile before cached visibility can indicate readiness", () => {
  let source = {};
  const state = { onlineMapEnabled: true, onlineMapStatus: "loading", map: { getSource: () => source }, loadedOnlineSources: new WeakSet() };
  const context = vm.createContext({ state, onlineProvider: () => ({ sourceId: "online-osm" }) });
  loadFunctions(context, ["onlineSourceReady"]);
  const event = { sourceId: "online-osm", isSourceLoaded: true };
  assert.equal(context.onlineSourceReady(event), false);
  assert.equal(context.onlineSourceReady({ ...event, tile: { state: "errored" } }), false);
  assert.equal(context.onlineSourceReady({ ...event, tile: { state: "loaded" } }), true);
  assert.equal(context.onlineSourceReady(event), true);
  state.onlineMapStatus = "degraded";
  assert.equal(context.onlineSourceReady(event), false);
  state.onlineMapStatus = "loading";
  source = {};
  assert.equal(context.onlineSourceReady(event), false);
});

async function liveFixture(styleLoaded = true) {
  let now = 1_000_000;
  let bounds = [0, 0, 1, 1];
  let catalog = { layers: [] };
  let nextTimer = 0;
  const timers = new Map();
  const requests = [];
  const sources = new Map();
  const layers = new Map();
  const map = {
    on: noop,
    hasImage: () => true,
    isStyleLoaded: () => styleLoaded,
    getBounds: () => ({ getWest: () => bounds[0], getSouth: () => bounds[1], getEast: () => bounds[2], getNorth: () => bounds[3] }),
    getSource: (id) => sources.get(id),
    addSource: (id, spec) => sources.set(id, { data: spec.data, writes: 0, setData(data) { this.data = data; this.writes += 1; } }),
    getLayer: (id) => layers.get(id),
    addLayer: (layer) => layers.set(layer.id, layer),
    setLayoutProperty: (id, key, value) => { layers.get(id).layout[key] = value; }
  };
  const context = vm.createContext({
    console: { warn: noop }, URLSearchParams, AbortController,
    Date: class extends Date { static now() { return now; } },
    window: {
      setInterval: (fn) => { timers.set(++nextTimer, fn); return nextTimer; },
      clearInterval: (id) => timers.delete(id),
      setTimeout: (fn) => { timers.set(++nextTimer, fn); return nextTimer; },
      clearTimeout: (id) => timers.delete(id)
    }
  });
  vm.runInContext(liveSource.replace(/^export /gm, ""), context);
  const LiveLayersModule = vm.runInContext("LiveLayersModule", context);
  const live = new LiveLayersModule(map, {
    escapeHtml: String,
    api: (url, options = {}) => {
      if (url === "/live/catalog") return Promise.resolve(catalog);
      const request = { url, ...options, ...deferred() };
      requests.push(request);
      // Intentionally ignore abort so response guards are tested independently of fetch.
      return request.promise;
    }
  });
  await flush();
  return {
    live, map, requests, sources, layers, timers,
    advance: (milliseconds) => { now += milliseconds; },
    viewport: (value) => { bounds = value; },
    configure: (value) => { catalog = value; },
    styleLoaded: (value) => { styleLoaded = value; },
    resetStyle: () => { sources.clear(); layers.clear(); }
  };
}

test("live polling accepts a slow successful response without overlapping requests", async () => {
  const fixture = await liveFixture();
  fixture.live.setVisible("aircraft", true);
  fixture.advance(5000);
  await fixture.live.refresh("aircraft");
  assert.equal(fixture.requests.length, 1);
  assert.equal(fixture.requests[0].signal.aborted, false);
  fixture.advance(1000);
  fixture.requests[0].resolve(collection("accepted"));
  await flush();
  assert.equal(fixture.sources.get("live-aircraft-source").data.features[0].id, "accepted");
  assert.equal(fixture.live.statuses.get("aircraft"), "ok");
  assert.equal(fixture.live.requests.size, 0);
});

test("server-side disable hides a live layer and stops its polling", async () => {
  const fixture = await liveFixture();
  fixture.live.setVisible("vessels", true);
  fixture.requests[0].resolve({ type: "FeatureCollection", features: [], properties: { status: "disabled" } });
  await flush();
  assert.equal(fixture.live.visible.has("vessels"), false);
  assert.equal(fixture.live.definitions.find((item) => item.id === "vessels").enabled, false);
  assert.equal(fixture.live.timer, null);
  fixture.advance(600_000);
  fixture.live.refreshVisible();
  assert.equal(fixture.requests.length, 1);
});

test("information-source tests preserve connecting and disabled states", async () => {
  const source = informationSource.slice(informationSource.indexOf("async function testSource("), informationSource.indexOf("async function testAll("));
  for (const status of ["disabled", "connecting", "unavailable", "ok"]) {
    const state = { catalog: { layers: [{ id: "vessels", label: "AIS" }] }, testing: new Set(), testResults: new Map(), testEvents: [] };
    const context = vm.createContext({
      state, TEST_QUERIES: { vessels: "bounds" }, performance: { now: () => 0 }, Date, encodeURIComponent,
      renderSources: noop, renderRail: noop, formatCount: String, refreshRuntime: async () => {},
      api: async () => ({ type: "FeatureCollection", features: [], properties: { status } })
    });
    vm.runInContext(source, context);
    await context.testSource("vessels");
    assert.equal(state.testResults.get("vessels").status, status === "ok" ? "ready" : status);
    assert.equal(state.testing.size, 0);
  }
});

test("a changed viewport cancels the old request and rejects its late response", async () => {
  const fixture = await liveFixture();
  fixture.live.setVisible("aircraft", true);
  fixture.viewport([10, 10, 11, 11]);
  const latest = fixture.live.refresh("aircraft", true);
  assert.equal(fixture.requests.length, 2);
  assert.equal(fixture.requests[0].signal.aborted, true);
  fixture.requests[0].resolve(collection("old"));
  await flush();
  assert.equal(fixture.sources.get("live-aircraft-source").writes, 0);
  fixture.requests[1].resolve(collection("new"));
  await latest;
  assert.equal(fixture.sources.get("live-aircraft-source").data.features[0].id, "new");
});

test("style reload reuses in-flight work and restores cached layer data", async () => {
  const fixture = await liveFixture();
  fixture.live.setVisible("aircraft", true);
  fixture.resetStyle();
  fixture.live.ensureLayers();
  fixture.live.refreshVisible(true);
  assert.equal(fixture.requests.length, 1);
  fixture.requests[0].resolve(collection("restored"));
  await flush();
  fixture.resetStyle();
  fixture.live.ensureLayers();
  assert.equal(fixture.sources.get("live-aircraft-source").data.features[0].id, "restored");
  assert.equal(fixture.layers.get("live-aircraft").layout.visibility, "visible");
});

test("style readiness mounts cached overlays while base sources are still loading", async () => {
  const fixture = await liveFixture(false);
  fixture.live.setVisible("earthquakes", true);
  fixture.requests[0].resolve(collection("received-before-style"));
  await flush();
  assert.equal(fixture.sources.size, 0, "do not mount before style readiness");
  fixture.live.ensureLayers(true);
  assert.equal(fixture.map.isStyleLoaded(), false, "base sources still have pending tiles");
  assert.equal(fixture.sources.get("live-earthquakes-source").data.features[0].id, "received-before-style");
  assert.equal(fixture.layers.get("live-earthquakes").layout.visibility, "visible");
  fixture.resetStyle();
  fixture.live.ensureLayers();
  assert.equal(fixture.sources.size, 0);
  fixture.live.ensureLayers(true);
  assert.equal(fixture.sources.get("live-earthquakes-source").data.features[0].id, "received-before-style");
  assert.equal(fixture.requests.length, 1, "style mounting must not duplicate the data request");
});

test("closing a live layer cancels requests and viewport refresh, including late success", async () => {
  const fixture = await liveFixture();
  fixture.live.setVisible("aircraft", true);
  fixture.live.scheduleViewportRefresh();
  fixture.live.setVisible("aircraft", false);
  assert.equal(fixture.requests[0].signal.aborted, true);
  assert.equal(fixture.timers.size, 0);
  fixture.live.scheduleViewportRefresh();
  assert.equal(fixture.timers.size, 0, "hidden layers must not schedule new viewport work");
  fixture.requests[0].resolve(collection("closed"));
  await flush();
  assert.equal(fixture.sources.get("live-aircraft-source").writes, 0);
  fixture.live.setVisible("aircraft", true);
  assert.equal(fixture.requests.length, 2);
});

test("catalog disable cancels a visible live layer and stops its polling", async () => {
  const fixture = await liveFixture();
  fixture.live.setVisible("aircraft", true);
  fixture.configure({ layers: [{ id: "aircraft", enabled: false }] });
  await fixture.live.loadCatalog();
  assert.equal(fixture.requests[0].signal.aborted, true);
  assert.equal(fixture.live.visible.has("aircraft"), false);
  assert.equal(fixture.timers.size, 0);
  fixture.requests[0].resolve(collection("disabled"));
  await flush();
  assert.equal(fixture.sources.get("live-aircraft-source").writes, 0);
});

test("failed refresh removes obsolete features even after a style reload", async () => {
  const fixture = await liveFixture();
  fixture.live.setVisible("aircraft", true);
  fixture.requests[0].resolve(collection("old"));
  await flush();
  const failed = fixture.live.refresh("aircraft", true);
  fixture.requests[1].reject(Error("connection lost"));
  await failed;
  assert.equal(fixture.sources.get("live-aircraft-source").data.features.length, 0);
  fixture.resetStyle();
  fixture.live.ensureLayers();
  assert.equal(fixture.sources.get("live-aircraft-source").data.features.length, 0);
});

test("successive settings for one layer are serialized while other layers remain responsive", async () => {
  const source = informationSource.slice(informationSource.indexOf("async function updateSetting("), informationSource.indexOf("async function testSource("));
  const state = { catalog: { layers: [{ id: "vessels" }, { id: "aircraft" }] }, pendingSettings: new Map() };
  const requests = [];
  const context = vm.createContext({
    state, renderAll: noop, showNotice: noop,
    api: (url, options) => {
      const request = { url, body: JSON.parse(options.body), ...deferred() };
      requests.push(request);
      return request.promise;
    }
  });
  vm.runInContext(source, context);
  const off = context.updateSetting("vessels", { enabled: false });
  const on = context.updateSetting("vessels", { enabled: true });
  const other = context.updateSetting("aircraft", { enabled: true });
  await flush();
  assert.deepEqual(requests.map((r) => r.url), ["/live/settings/vessels", "/live/settings/aircraft"]);
  requests[1].resolve({ layer: requests[1].body });
  await other;
  requests[0].resolve({ layer: requests[0].body });
  await off;
  await flush();
  requests[2].resolve({ layer: requests[2].body });
  await on;
  assert.equal(state.catalog.layers[0].enabled, true);
  assert.equal(state.catalog.enabledCount, 2);
  assert.equal(state.pendingSettings.size, 0);
});

test("failed live requests respect the configured interval before retry", async () => {
  const fixture = await liveFixture();
  fixture.live.setVisible("aircraft", true);
  fixture.requests[0].reject(new Error("offline"));
  await flush();
  fixture.advance(5000);
  await fixture.live.refresh("aircraft");
  assert.equal(fixture.requests.length, 1);
  fixture.advance(5000);
  fixture.live.refresh("aircraft");
  assert.equal(fixture.requests.length, 2);
});

function routeFixture() {
  const requests = [];
  const state = {
    route: {
      locations: [{ longitude: 1, latitude: 1, name: "A" }, { longitude: 2, latitude: 2, name: "B" }],
      costing: "auto", result: null, resultInput: null, requestId: 0, controller: null, locationSearchIds: [0, 0], drafts: [null, null]
    },
    map: { fitBounds: noop, easeTo: noop, getZoom: () => 10, getCenter: () => ({ lng: 1, lat: 1 }) }
  };
  const elements = Object.fromEntries(["routeResult", "routeEmpty", "routeSaveButton", "routeSpeakButton", "routePanel", "routeButton", "routeStartLabel", "routeEndLabel"]
    .map((id) => [id, { classList: { remove: noop }, value: "" }]));
  const context = vm.createContext({
    console, state, elements, AbortController,
    icons: noop, updateRoutePanel: noop, updateRouteSource: noop, updateRouteCoverageStatus: noop,
    rememberRouteLocation: noop, setMode: noop, showToast: noop, refreshAfterWrite: async () => true,
    renderRouteResult: () => { elements.routeSaveButton.disabled = false; },
    maplibregl: { LngLatBounds: class { extend() { return this; } } },
    document: { body: { classList: { contains: () => false, remove: noop } }, querySelectorAll: () => [] },
    api: (url, options = {}) => {
      const request = { url, ...options, ...deferred() };
      requests.push(request);
      return request.promise;
    }
  });
  loadFunctions(context, ["trackBounds", "lineSegments", "invalidateRoute", "clearRoute", "setRouteLocation", "runRoute", "saveRouteTrack", "routePointLabel", "setRouteCosting", "editRouteLocation", "closeRoutePanel", "searchRouteLocation"]);
  return { context, state, elements, requests, call: (name, ...args) => context[name](...args) };
}

const routeResult = (end) => ({ geometry: { type: "LineString", coordinates: [[1, 1], end] }, summary: {} });

test("endpoint changes invalidate the old route before reverse lookup and save one input snapshot", async () => {
  const fixture = routeFixture();
  const oldCalculation = fixture.call("runRoute");
  const selection = fixture.call("setRouteLocation", 1, [3, 3]);
  const routes = fixture.requests.filter((item) => item.url === "/route");
  const reverse = fixture.requests.find((item) => item.url.startsWith("/reverse"));
  assert.equal(routes.length, 2, "new geometry calculation must not await reverse lookup");
  assert.equal(routes[0].signal.aborted, true);
  routes[0].resolve(routeResult([2, 2]));
  await oldCalculation;
  assert.equal(fixture.state.route.result, null);
  assert.equal(fixture.elements.routeSaveButton.disabled, true);
  routes[1].resolve(routeResult([3, 3]));
  await flush();
  reverse.resolve({ name: "C" });
  await selection;
  assert.equal(fixture.state.route.locations[1].name, "C");
  assert.equal(fixture.state.route.resultInput.locations[1].longitude, 3);
  const saving = fixture.call("saveRouteTrack");
  const saved = fixture.requests.find((item) => item.url === "/tracks");
  const body = JSON.parse(saved.body);
  assert.equal(body.name, "A 至 3.00000, 3.00000");
  assert.deepEqual(body.geometry.coordinates.at(-1), [3, 3]);
  assert.equal(body.activity, "driving");
  saved.resolve({});
  await saving;
});

test("changing costing clears the old result while the replacement request fails", async () => {
  const fixture = routeFixture();
  const first = fixture.call("runRoute");
  fixture.requests[0].resolve(routeResult([2, 2]));
  await first;
  const replacement = fixture.call("setRouteCosting", "pedestrian");
  assert.equal(fixture.state.route.result, null);
  assert.equal(fixture.state.route.resultInput, null);
  assert.equal(fixture.elements.routeSaveButton.disabled, true);
  assert.equal(JSON.parse(fixture.requests[1].body).costing, "pedestrian");
  fixture.requests[1].reject(new Error("no route"));
  await replacement;
  await fixture.call("saveRouteTrack");
  assert.equal(fixture.requests.filter((item) => item.url === "/tracks").length, 0);
});

test("editing and closing route inputs discard in-flight route and location search results", async () => {
  const fixture = routeFixture();
  const calculation = fixture.call("runRoute");
  fixture.call("editRouteLocation", 1);
  assert.equal(fixture.requests[0].signal.aborted, true);
  fixture.requests[0].resolve(routeResult([2, 2]));
  await calculation;
  assert.equal(fixture.state.route.result, null);
  fixture.elements.routeEndLabel.value = "C";
  const search = fixture.call("searchRouteLocation", 1);
  fixture.call("closeRoutePanel");
  for (const request of fixture.requests.slice(1)) request.resolve({ results: [{ longitude: 3, latitude: 3, name: "C" }] });
  await search;
  assert.equal(fixture.state.route.locations[1], null);
  assert.equal(fixture.requests.filter((item) => item.url === "/route").length, 1);
});

test("unresolved route input survives costing changes and clears with the route", async () => {
  const fixture = routeFixture();
  loadFunctions(fixture.context, ["updateRoutePanel"]);
  fixture.elements.routeEndLabel.value = "上海";
  fixture.call("editRouteLocation", 1);
  await fixture.call("setRouteCosting", "pedestrian");
  assert.equal(fixture.elements.routeEndLabel.value, "上海");
  assert.equal(fixture.state.route.locations[1], null);
  assert.equal(fixture.requests.length, 0);
  fixture.call("clearRoute");
  assert.equal(fixture.elements.routeEndLabel.value, "");
});

test("removing the last installed pack clears the style catalog and its layers", () => {
  let appliedStyle;
  const state = {
    catalog: { datasets: [{ id: "only-pack", installed: true }] },
    mapPacks: [{ id: "only-pack", installed: false }], renderedPackIds: ["only-pack"],
    map: { isStyleLoaded: () => true, setStyle: (style) => { appliedStyle = style; } }
  };
  const context = vm.createContext({ state, indexRenderedPackLayers: noop, window: {
    TerraSysMapStyle: { create: (catalog) => ({ style: { layers: catalog.datasets.map((pack) => ({ id: pack.id })) }, groups: new Map() }) }
  } });
  loadFunctions(context, ["renderingMapCatalog", "mapStyleCatalog", "syncInstalledCatalogDatasets", "syncMapStyleForInstalledPacks"]);
  context.syncInstalledCatalogDatasets();
  assert.equal(context.syncMapStyleForInstalledPacks(), true);
  assert.equal(state.catalog.datasets.length, 0);
  assert.equal(appliedStyle.layers.length, 0);
  assert.equal(state.renderedPackIds.length, 0);
});

function searchFixture() {
  const requests = [];
  const timers = new Map();
  let nextTimer = 0;
  const state = { searchSuggestionTimer: null, searchSuggestionRequestId: 0, searchSuggestionController: null };
  const elements = { searchInput: { value: "", setAttribute: noop }, searchSuggestions: { hidden: true } };
  const context = vm.createContext({
    state, elements, AbortController,
    setTimeout: (callback) => { timers.set(++nextTimer, callback); return nextTimer; },
    clearTimeout: (id) => timers.delete(id),
    unifiedSearch: (query, limit, options) => { const request = { query, ...options, ...deferred() }; requests.push(request); return request.promise; },
    localSearchExtras: (query) => [{ id: `fallback-${query}` }],
    renderSearchSuggestions: (results) => { elements.searchSuggestions.results = results; elements.searchSuggestions.hidden = !results.length; }
  });
  loadFunctions(context, ["closeSearchSuggestions", "scheduleSearchSuggestions"]);
  return {
    context, requests, elements,
    input: (value) => { elements.searchInput.value = value; context.scheduleSearchSuggestions(); },
    start: () => { const callback = timers.get(state.searchSuggestionTimer); timers.delete(state.searchSuggestionTimer); return callback(); }
  };
}

test("search suggestions ignore reversed responses for different queries", async () => {
  const fixture = searchFixture();
  fixture.input("南京");
  const old = fixture.start();
  fixture.input("上海");
  const latest = fixture.start();
  assert.equal(fixture.requests[0].signal.aborted, true);
  fixture.requests[1].resolve([{ id: "shanghai" }]);
  await latest;
  fixture.requests[0].resolve([{ id: "nanjing" }]);
  await old;
  assert.equal(fixture.elements.searchSuggestions.results[0].id, "shanghai");
});

test("clearing or dismissing suggestions prevents both late results and error fallbacks", async () => {
  const fixture = searchFixture();
  fixture.input("南京");
  const old = fixture.start();
  fixture.input("");
  fixture.requests[0].resolve([{ id: "nanjing" }]);
  await old;
  assert.equal(fixture.elements.searchSuggestions.hidden, true);
  fixture.input("上海");
  const dismissed = fixture.start();
  fixture.context.closeSearchSuggestions();
  fixture.requests[1].reject(new Error("late failure"));
  await dismissed;
  assert.equal(fixture.elements.searchSuggestions.hidden, true);
  assert.equal(fixture.requests[1].signal.aborted, true);
});

function personalFixture() {
  const messages = [];
  const submit = { disabled: false };
  const state = { searchQuery: "", searchIntent: 0, refreshId: 0, pendingCollections: new Set(), map: { getSource: noop } };
  const makeSelect = () => ({
    options: [], querySelector() { return this.options.find((option) => option.dataset.custom); },
    add(option) { this.options.push(option); option.remove = () => this.options.splice(this.options.indexOf(option), 1); },
    set value(value) { this.selected = this.options.find((option) => option.value === value); },
    get value() { return this.selected?.value || ""; }
  });
  const feedback = () => ({ classList: { toggle: noop }, textContent: "" });
  const elements = new Proxy({
    placeDialog: { open: false, close() { this.open = false; }, showModal() { this.open = true; } },
    placeForm: { querySelector: () => submit }, trackForm: { querySelector: () => submit },
    placeCategory: makeSelect(), trackActivity: makeSelect(),
    placeFeedback: feedback(), trackFeedback: feedback(), collectionFeedback: feedback(),
    placeCollectionChoices: { querySelectorAll: () => [] },
    gpxInput: { files: [{ name: "tracks.gpx", size: 98, lastModified: 1 }] },
    refreshWarning: { hidden: true }
  }, { get: (obj, key) => obj[key] ??= { value: "" } });
  const context = vm.createContext({
    state, elements, setTimeout: noop, crypto: require("node:crypto").webcrypto,
    FormData: class { append() {} }, showToast: (message) => messages.push(message),
    Option: class { constructor(text, value) { Object.assign(this, { text, value, dataset: {} }); } },
    featureCollections: () => [], renderPlaceCollectionChoices: noop,
    setMode: noop, updateStatus: noop, renderCollectionControls: noop, updateListCaption: noop,
    renderPersonalList: noop, updateSearchMap: noop, api: async () => []
  });
  loadFunctions(context, ["refreshData", "refreshAfterWrite", "retryPersonalRefresh", "importGpx",
    "editorFeedback", "featureTags", "formatEditorTags", "readEditorTags", "selectEditorValue",
    "openPlaceDialog", "placeDraft", "savePlace", "trackDraft", "newOperationId"]);
  return { state, elements, messages, context, submit };
}

test("GPX refresh failure retains the commit result and retries only GETs", async () => {
  const { context, elements, messages } = personalFixture();
  let failed = true;
  const keys = [];
  context.api = async (url, options) => {
    if (url === "/imports/gpx") {
      keys.push(options.headers["Idempotency-Key"]);
      return { count: 2 };
    }
    if (failed && url === "/status") throw Error("status timeout");
    return [];
  };
  await context.importGpx();
  assert.match(messages[0], /已导入 2 条轨迹/);
  assert.match(elements.refreshMessage.textContent, /已导入 2 条轨迹.*刷新失败/);
  assert.equal(elements.refreshWarning.hidden, false);
  failed = false;
  await context.retryPersonalRefresh();
  assert.equal(elements.refreshWarning.hidden, true);
  assert.equal(keys.length, 1);
});

test("GPX resubmission reuses the operation key only until a response is received", async () => {
  const { context } = personalFixture();
  const keys = [];
  context.api = async (url, options) => {
    if (url !== "/imports/gpx") return [];
    keys.push(options.headers["Idempotency-Key"]);
    if (keys.length === 1) throw Error("response lost");
    return { count: 1 };
  };
  await context.importGpx();
  await context.importGpx();
  await context.importGpx();
  assert.ok(keys[0]);
  assert.equal(keys[0], keys[1]);
  assert.notEqual(keys[1], keys[2]);
});

test("repeated submit stores a place once and late success cannot close the next editor", async () => {
  const { context, elements, submit } = personalFixture();
  const writes = [];
  const event = { preventDefault: noop };
  context.api = (url, options) => {
    if (!options) return [];
    const request = { ...deferred(), payload: JSON.parse(options.body) };
    writes.push(request);
    return request.promise;
  };
  context.openPlaceDialog([1, 2]);
  elements.placeName.value = "A";
  const saving = context.savePlace(event);
  await context.savePlace(event);
  assert.equal(writes.length, 1);
  assert.ok(writes[0].payload.id);
  assert.equal(submit.disabled, true);
  elements.placeDialog.close();
  context.openPlaceDialog([3, 4]);
  elements.placeName.value = "B";
  const savingB = context.savePlace(event);
  writes[0].resolve({});
  await saving;
  assert.equal(elements.placeDialog.open, true);
  assert.equal(submit.disabled, true);
  assert.notEqual(writes[0].payload.id, writes[1].payload.id);
  writes[1].reject(Error("timeout"));
  await savingB;
  assert.equal(submit.disabled, false);
  const retry = context.savePlace(event);
  assert.equal(writes[2].payload.id, writes[1].payload.id);
  writes[2].resolve({});
  await retry;
  assert.equal(elements.placeDialog.open, false);
});

test("older refresh cannot replace new personal rows or a newer search intent", async () => {
  const { state, context } = personalFixture();
  const slow = deferred();
  context.api = async () => [state.searchQuery];
  context.unifiedSearch = (q) => q === "A" ? slow.promise : [q];
  state.searchQuery = "A";
  const first = context.refreshData();
  state.searchQuery = "B";
  await context.refreshData();
  slow.resolve(["A"]);
  assert.equal(await first, false);
  for (const field of ["places", "tracks", "collections", "searchResults"]) assert.equal(state[field][0], "B");
  const last = context.refreshData();
  state.searchIntent++;
  state.searchQuery = "";
  state.resultMode = "nearby";
  state.searchResults = ["nearby"];
  assert.equal(await last, false);
  assert.equal(state.searchResults[0], "nearby");
});

test("partial batch keeps failed selections, updates successes and notices fast completion", async () => {
  const source = fs.readFileSync(path.join(__dirname, "../web/src/resources.js"), "utf8");
  const state = { selected: new Set(["A", "B", "C"]), knownJobStates: new Map(), submittedJobs: new Set() };
  const attempted = [], notices = [], updates = [];
  const context = vm.createContext({
    state, render: noop, highlightActivityRail: noop, announceResourceChange: (job) => updates.push(job.id),
    showNotice: (message) => notices.push(message), api: async (url, options) => {
      const id = JSON.parse(options.body).resourceId;
      attempted.push(id);
      if (id === "B") throw Error("409");
      return { id };
    },
    refresh: async () => context.detectJobTransitions([{ id: "A", status: "succeeded" }, { id: "C", status: "queued" }])
  });
  vm.runInContext(source.slice(source.indexOf("function detectJobTransitions"), source.indexOf("async function api("))
    + source.slice(source.indexOf("async function createBulkJobs"), source.indexOf("async function showVersions")), context);
  assert.equal(context.detectJobTransitions([{ id: "historical", status: "succeeded" }]), false);
  await context.createBulkJobs([...state.selected], "remove");
  assert.deepEqual(attempted, ["A", "B", "C"]);
  assert.deepEqual([...state.selected], ["B"]);
  assert.deepEqual([...state.submittedJobs], ["C"]);
  assert.match(notices[0], /2 项.*1 项.*B/);
  assert.deepEqual(updates, ["A"]);
  assert.equal(context.detectJobTransitions([{ id: "A", status: "succeeded" }, { id: "C", status: "succeeded" }]), true);
  assert.deepEqual(updates, ["A", "C"]);
});

test("metadata edits use the original point rather than zoom-dependent map geometry", async () => {
  const { context, state, elements } = personalFixture();
  loadFunctions(context, ["findFeature"]);
  const original = [118.895741238, 32.052721912];
  const places = [{ type: "Feature", properties: { id: "p", name: "A", version: 3 }, geometry: { coordinates: original } }];
  state.places = { features: places };
  context.refreshAfterWrite = async () => false;
  const writes = [];
  context.api = async (_, options) => writes.push(JSON.parse(options.body));
  for (const coordinates of [[118.8954163, 32.0528988], original]) {
    context.openPlaceDialog({ ...places[0], geometry: { coordinates } });
    elements.placeNote.value = "changed";
    await context.savePlace({ preventDefault: noop });
  }
  assert.deepEqual(writes.map((p) => [p.longitude, p.latitude]), [original, original]);
  assert.ok(writes.every((p) => p.preserve_geometry));
  state.places.features = [];
  context.openPlaceDialog(places[0]);
  assert.equal(elements.placeDialog.open, false);
});

test("late track save cannot close a replacement editor or its detail view", async () => {
  const { context, state, elements } = personalFixture();
  const first = deferred();
  state.tracks = { features: ["A", "B"].map((id) => ({ properties: { id, version: 1 }, geometry: {} })) };
  elements.trackDialog = { ...elements.placeDialog };
  elements.trackName.focus = noop;
  let closed = false;
  Object.assign(context, { api: () => first.promise, closeMapFeatureDetail: () => { closed = true; }, refreshAfterWrite: noop });
  loadFunctions(context, ["openTrackDialog", "saveTrack"]);
  context.openTrackDialog(state.tracks.features[0]);
  const saving = context.saveTrack({ preventDefault: noop });
  elements.trackDialog.close();
  context.openTrackDialog(state.tracks.features[1]);
  elements.trackNote.value = "draft";
  first.resolve({});
  await saving;
  assert.equal(elements.trackDialog.open, true);
  assert.equal(elements.trackNote.value, "draft");
  assert.equal(closed, false);
});

test("obsolete geolocation cannot replace a typed origin or enter route mode", () => {
  const { context, state, elements } = routeFixture();
  const callbacks = [];
  const effects = [];
  context.navigator = { geolocation: { getCurrentPosition: (ok, fail) => callbacks.push({ ok, fail }) } };
  context.setMode = (mode) => effects.push(mode);
  context.showToast = (message) => effects.push(message);
  loadFunctions(context, ["useCurrentRouteLocation"]);
  context.useCurrentRouteLocation();
  elements.routeStartLabel.value = "manual";
  context.editRouteLocation(0);
  callbacks[0].ok({ coords: { longitude: 1, latitude: 2 } });
  assert.equal(state.route.drafts[0], "manual");
  context.useCurrentRouteLocation();
  context.closeRoutePanel();
  effects.length = 0;
  callbacks[1].ok({ coords: { longitude: 1, latitude: 2 } });
  callbacks[1].fail();
  assert.deepEqual(effects, []);
});

test("photo timeouts cannot overwrite a newer load and a rejected verify has just one error", async () => {
  const pending = deferred();
  const messages = [];
  const state = { detailRequestId: 1, mapPacks: [{ id: "pack" }] };
  const elements = { detailMediaGrid: {} };
  const context = vm.createContext({ state, elements, icons: noop, escapeHtml: String, api: () => pending.promise,
    showToast: (message, error) => messages.push({ message, error }) });
  loadFunctions(context, ["loadPersonalMedia", "queueMaintenanceJob", "verifyRegionPack"]);
  state.selectedMapFeature = { feature: { properties: { id: "p" } } };
  const old = context.loadPersonalMedia("place", "p");
  context.api = async () => [{ id: "current", content_url: "new.jpg" }];
  await context.loadPersonalMedia("place", "p");
  pending.reject(new Error("stale"));
  await old;
  assert.match(elements.detailMediaGrid.innerHTML, /new.jpg/);
  context.api = async () => { throw new Error("409"); };
  await context.verifyRegionPack("pack");
  assert.equal(messages.length, 1);
  assert.ok(messages[0].error);
});

test("elevation gaps break the curve and only real zeros enter the range", () => {
  let paths = 0;
  const canvas = new Proxy({ beginPath: () => { paths++; } }, { get: (obj, key) => obj[key] || noop });
  const elements = { routeProfileSection: {}, routeElevationRange: {}, routeProfileCanvas: { width: 240, height: 120, getContext: () => canvas } };
  const context = vm.createContext({ elements });
  loadFunctions(context, ["drawRouteProfile"]);
  const draw = (heights) => context.drawRouteProfile(heights.map((elevation_m, distance_m) => ({ elevation_m, distance_m })));
  draw([null, null]);
  assert.ok(elements.routeProfileSection.hidden);
  draw([1500, 1550, null, 1650, 1700]);
  assert.equal(elements.routeElevationRange.textContent, "1500–1700 m");
  assert.equal(paths, 2);
  draw([0, 12]);
  assert.equal(elements.routeElevationRange.textContent, "0–12 m");
});

test("terrain revision switches both map protocols once without reloading the editor", async () => {
  const changes = [], removed = [];
  const state = {
    elevationRevision: "a", terrainDemSource: { sharedDemProtocolId: "old-dem", contourProtocolId: "old-lines" },
    map: { getSource: (id) => ({ setTiles: (tiles) => changes.push([id, ...tiles]) }) }
  };
  const context = vm.createContext({
    state, maplibregl: { removeProtocol: (id) => removed.push(id) },
    createTerrainDemSource: (version) => ({ manager: { loaded: Promise.resolve() },
      sharedDemProtocolUrl: "dem-" + version, contourProtocolUrl: () => "lines-" + version })
  });
  loadFunctions(context, ["terrainContourUrl", "refreshTerrainSource"]);
  for (const version of ["a", "b", "b"]) await context.refreshTerrainSource(version);
  assert.deepEqual(changes, [["terrain-dem", "dem-b"], ["terrain-contours", "lines-b"]]);
  assert.deepEqual(removed, ["old-dem", "old-lines"]);
});

function inventoryFixture(api) {
  const source = fs.readFileSync(path.join(__dirname, "../web/src/resources.js"), "utf8");
  const notices = [];
  const renders = [];
  const state = { selected: new Set(["A", "removed"]), packs: [{ id: "A", upstreamSourceSequence: "100" }] };
  const context = vm.createContext({
    state, api, setTimeout: (resolve) => resolve(), showNotice: (notice) => notices.push(notice),
    render: () => renders.push([state.inventory.generatedAt, state.packs[0].upstreamSourceSequence])
  });
  vm.runInContext(source.slice(source.indexOf("function updateState"), source.indexOf("async function refresh(")), context);
  return { context, notices, state, renders };
}

test("upstream completion waits for matching package rows and updates bulk selection", async () => {
  const packList = deferred();
  const replies = [
    { generatedAt: "local", upstream: { checkedAt: "before" } },
    { generatedAt: "upstream", upstream: { checkedAt: "after" } }
  ];
  const calls = [];
  const { context, notices, renders, state } = inventoryFixture((url) => {
    calls.push(url);
    return url === "/map-packs" ? packList.promise : replies.shift();
  });
  const watching = context.watchInventoryRefresh("old", { previousCheck: "before" });
  await flush();
  assert.deepEqual(calls, ["/resources?cached=true", "/resources?cached=true", "/map-packs"]);
  assert.deepEqual(notices, []);
  assert.deepEqual(renders, []);
  packList.resolve({ packs: [{ id: "A", installed: true, upstreamSourceSequence: "101", updateAvailable: true }] });
  await watching;
  assert.deepEqual(renders, [["upstream", "101"]]);
  assert.deepEqual([...state.selected], ["A"]);
  assert.ok(state.packs[0].updateAvailable);
  assert.deepEqual(notices, ["上游版本检查完成"]);
});

test("an older package response cannot overwrite a newer inventory", async () => {
  const stale = deferred();
  let scans = 0;
  const { context, renders, notices } = inventoryFixture((url) => {
    if (url === "/map-packs") return scans === 1 ? stale.promise : { packs: [{ id: "A", upstreamSourceSequence: "102" }] };
    return { generatedAt: ++scans, upstream: { checkedAt: String(scans) } };
  });
  const first = context.watchInventoryRefresh("old", { previousCheck: "0" });
  await flush();
  await context.watchInventoryRefresh("old", { previousCheck: "1" });
  stale.resolve({ packs: [{ id: "A", upstreamSourceSequence: "101" }] });
  await first;
  assert.deepEqual(renders, [[2, "102"]]);
  assert.deepEqual(notices, ["上游版本检查完成"]);
});

function collectionFixture() {
  const { context, state, elements } = personalFixture();
  const writes = [];
  elements.collectionDialog.open = true;
  elements.collectionName.focus = noop;
  state.collections = ["A", "B"].map((id) => ({ id, name: "collection " + id, color: "#ffffff", updated_at: "2026-12-12T00:00:00.123456Z" }));
  context.window = { confirm: () => true };
  context.refreshAfterWrite = noop;
  context.api = (url, options) => {
    const request = { url, method: options.method, payload: options.body && JSON.parse(options.body), ...deferred() };
    writes.push(request);
    return request.promise;
  };
  loadFunctions(context, ["resetCollectionForm", "collectionDraft", "mergeCollectionDraft", "saveCollection", "handleCollectionManagerClick"]);
  const save = () => context.saveCollection({ preventDefault: noop });
  const click = (id, action) => context.handleCollectionManagerClick({
    target: { closest: (q) => q === "[data-collection-id]" ? { dataset: { collectionId: id } } : q === "[data-collection-" + action + "]" }
  });
  return { context, elements, writes, click, save };
}

test("a collection save or deletion cannot reset another editor or change PUT to POST", async () => {
  for (const action of ["save", "delete"]) {
    const { elements, writes, click, save } = collectionFixture();
    await click("A", "edit");
    const first = action === "delete" ? click("A", "delete") : save();
    await click("B", "edit");
    elements.collectionNote.value = "Draft B";
    writes[0].resolve({ id: "A" });
    await first;
    assert.equal(elements.collectionId.value, "B");
    assert.equal(elements.collectionNote.value, "Draft B");
    const next = save();
    assert.equal(writes[1].method, "PUT");
    assert.equal(writes[1].url, "/collections/B");
    writes[1].resolve({ id: "B" });
    await next;
    assert.equal(elements.collectionId.value, "");
  }
});

test("editing during create preserves the draft and the new collection ID", async () => {
  const { context, elements, writes, save } = collectionFixture();
  context.resetCollectionForm();
  elements.collectionName.value = "new";
  const first = save();
  await save();
  assert.equal(writes.length, 1);
  elements.collectionNote.value = "added while saving";
  writes[0].resolve({ id: "new-id", updated_at: "v1" });
  await first;
  assert.equal(elements.collectionNote.value, "added while saving");
  assert.equal(elements.collectionId.value, "new-id");
  const next = save();
  assert.equal(writes[1].url, "/collections/new-id");
  assert.equal(writes[1].payload.updated_at, "v1");
  writes[1].resolve({ id: "new-id" });
  await next;
});

test("first upload and last deletion update photo markers and protect replacement details", async () => {
  const { context, state, elements } = personalFixture();
  const markers = [], grids = [], deleting = deferred();
  let count = 0;
  context.window = { confirm: () => true };
  context.api = async (url, options) => {
    if (options?.method === "POST") { count = 1; return { id: "photo" }; }
    if (options?.method === "DELETE") { await deleting.promise; count = 0; return {}; }
    if (url === "/places.geojson") return { features: [{ properties: { id: "A", media_count: count } }] };
    return [];
  };
  context.loadPersonalMedia = (kind, id) => grids.push(id);
  state.map.getSource = (id) => id === "personal-places" ? {
    setData: (places) => markers.push(places.features[0].properties.media_count)
  } : null;
  loadFunctions(context, ["uploadPersonalPhoto", "handleDetailMediaClick", "refreshAfterMediaWrite"]);
  state.selectedMapFeature = { kind: "personal", feature: { properties: { id: "A" } } };
  state.activePhotoTarget = { kind: "personal", id: "A" };
  elements.photoInput.files = [{}];
  await context.uploadPersonalPhoto();
  assert.deepEqual(markers, [1]);
  const removal = context.handleDetailMediaClick({ target: { closest: () => ({ dataset: { mediaDelete: "photo" } }) } });
  state.selectedMapFeature = { kind: "personal", feature: { properties: { id: "B" } } };
  deleting.resolve();
  await removal;
  assert.deepEqual(markers, [1, 0]);
  assert.deepEqual(grids, ["A"]);
});

test("late personal record deletion preserves the user's new selection", async () => {
  const { context, state } = personalFixture();
  const first = deferred();
  const closed = [], saved = [];
  context.window = { confirm: () => true };
  context.api = () => first.promise;
  context.closeMapFeatureDetail = () => closed.push(state.selectedMapFeature.kind);
  context.refreshAfterWrite = (message) => saved.push(message);
  loadFunctions(context, ["deleteSelectedPersonalRecord"]);
  state.selectedMapFeature = { kind: "personal", feature: { properties: { id: "A" } } };
  const removal = context.deleteSelectedPersonalRecord();
  state.selectedMapFeature = { kind: "track", feature: { properties: { id: "B" } } };
  first.resolve();
  await removal;
  assert.deepEqual(closed, []);
  assert.deepEqual(saved, ["点位已删除"]);
  await context.deleteSelectedPersonalRecord();
  assert.deepEqual(closed, ["track"]);
});

test("GPX reports skipped tracks and skipped segments separately", async () => {
  const { context, messages } = personalFixture();
  context.api = async (url) => url === "/imports/gpx" ? { count: 3, skippedTracks: 1, skippedSegments: 2 } : [];
  await context.importGpx();
  assert.match(messages[0], /已导入 3 条轨迹.*跳过1 条轨迹和2 个片段/);
});

test("track and place edits keep custom types, quoted tags and drafts submitted during a pending write", async () => {
  for (const kind of ["track", "place"]) {
    const { context, state, elements } = personalFixture();
    const writes = [], pending = deferred();
    const tags = ["Taiwan, Taipei", 'Museum "A"', "part 3"];
    const feature = { type: "Feature", properties: {
      id: "demo", version: 4, name: "Test", category: "restaurant", activity: "running", note: "old", tags
    }, geometry: { type: "Point", coordinates: [118, 32] } };
    state.tracks = state.places = { features: [feature] };
    elements.trackDialog = { ...elements.placeDialog };
    elements.trackName.focus = noop;
    context.refreshAfterWrite = noop;
    context.closeMapFeatureDetail = noop;
    context.api = (url, options) => {
      writes.push(JSON.parse(options.body));
      return pending.promise;
    };
    loadFunctions(context, ["findFeature", "openTrackDialog", "saveTrack"]);
    const isPlace = kind === "place";
    (isPlace ? context.openPlaceDialog : context.openTrackDialog)(feature);
    const save = () => (isPlace ? context.savePlace : context.saveTrack)({ preventDefault: noop });
    const note = elements[kind + "Note"], dialog = elements[kind + "Dialog"];
    note.value = "first";
    const saving = save();
    assert.deepEqual(writes[0].tags, tags);
    assert.equal(isPlace ? writes[0].category : writes[0].activity, isPlace ? "restaurant" : "running");
    note.value = "more changes";
    pending.resolve({ id: "demo", version: 5 });
    await saving;
    assert.equal(dialog.open, true);
    assert.equal(note.value, "more changes");
    elements[kind + "Tags"].value += ", next";
    await save();
    assert.equal(writes[1].version, 5);
    assert.equal(writes[1].note, "more changes");
    assert.deepEqual(writes[1].tags, [...tags, "next"]);
    assert.equal(dialog.open, false);
  }
});

test("continued editing after place creation switches to PUT and retains the new version", async () => {
  const { context, elements } = personalFixture();
  const created = deferred(), sent = [];
  context.api = (url, options) => {
    sent.push([url, options.method, JSON.parse(options.body).version]);
    return created.promise;
  };
  context.refreshAfterWrite = noop;
  context.openPlaceDialog([118, 32]);
  elements.placeName.value = "A";
  const first = context.savePlace({ preventDefault: noop });
  elements.placeName.value = "B";
  created.resolve({id:"new",version:1});
  await first;
  assert.equal(elements.placeDialog.open, true);
  await context.savePlace({ preventDefault: noop });
  assert.deepEqual(sent, [["/places", "POST", undefined], ["/places/new", "PUT", 1]]);
});

test("reopening a pending collection keeps its draft and advances the exact concurrency token", async () => {
  const { elements, writes, click, save } = collectionFixture();
  await click("A", "edit");
  elements.collectionNote.value = "keep";
  const pending = save();
  await click("A", "edit");
  assert.equal(elements.collectionNote.value, "keep");
  elements.collectionName.value = "rename";
  assert.equal(writes[0].payload.updated_at, "2026-12-12T00:00:00.123456Z");
  writes[0].resolve({ ...writes[0].payload, id: "A", updated_at: "v2" });
  await pending;
  const next = save();
  assert.equal(writes[1].payload.updated_at, "v2");
  assert.equal(writes[1].payload.note, "keep");
  writes[1].resolve({ id: "A" });
  await next;
});

test("collection conflicts preserve input and merge only untouched fields after review", async () => {
  const { context, elements, writes, click, save } = collectionFixture();
  await click("A", "edit");
  elements.collectionName.value = "my title";
  for (const code of ["collection_name_taken","collection_changed"]) {
    const pending = save();
    writes.at(-1).reject(Object.assign(Error("conflict"), {status:409, code}));
    await pending;
    assert.equal(elements.collectionFeedback.textContent, "conflict");
    assert.equal(elements.collectionName.value, "my title");
    assert.equal(elements.collectionMerge.hidden, code === "collection_name_taken");
  }
  context.api = async () => [{id:"A", name:"collection A", note:"their note", color:"#ffffff", updated_at:"latest"}];
  await context.mergeCollectionDraft();
  assert.equal(elements.collectionNote.value, "their note");
  assert.equal(elements.collectionName.value, "my title");
  assert.equal(context.state.collectionSession.original.updated_at, "latest");
  assert.equal(elements.collectionMerge.hidden, true);
});

test("track navigation and rendering use the short arc, and nearby does not connect separate GPX legs", async () => {
  const { context, state, elements } = personalFixture();
  loadFunctions(context, ["lineSegments", "distanceToTrack", "relatedTracksForPlace", "trackBounds",
    "renderedLineGeometry", "renderedTracks", "showPersonalTrackDetail"]);
  const crossing = { type:"LineString", coordinates:[[179.9,51.1],[-179.9,51.1]] };
  const parts = { type:"MultiLineString", coordinates:[[[0,0],[3,0]],[[5,0],[6,0]]] };
  const tracks = [crossing, parts].map((geometry,id) => ({ geometry, properties:{id} }));
  state.tracks = {features:tracks};
  assert.ok(context.trackBounds(crossing)[1][0] - context.trackBounds(crossing)[0][0] < 1);
  const display = context.renderedTracks(state.tracks);
  assert.equal(display.features[0].geometry.type, "MultiLineString");
  assert.equal(display.features[1], tracks[1]);
  assert.equal(crossing.coordinates.length, 2);
  assert.ok(context.distanceToTrack([180,51.1], crossing) < 10);
  assert.ok(context.distanceToTrack([0,51.1], crossing) > 5000000);
  assert.equal(context.relatedTracksForPlace([0,0]).length, 1);
  assert.ok(context.distanceToTrack([1.5,0], parts) < 0.01);
  assert.equal(context.relatedTracksForPlace([4,0]).length, 0);
  assert.equal(context.distanceToTrack([0,0], {type:"LineString",coordinates:[[0,0],[0,0]]}), 0);
  Object.assign(context, {closeRoutePanel:noop,resetDetailContext:noop,renderDetailRows:noop,
    formatDate:noop,setDetailButton:noop,setSelectedFeatureMarker:noop,icons:noop,loadPersonalMedia:noop,
    document:{body:{classList:{add:noop}}}});
  elements.detailAvailability.dataset = {};
  await context.showPersonalTrackDetail(tracks[0]);
  assert.deepEqual([...state.selectedMapFeature.coordinate], [179.9,51.1]);
});

test("offline upstream responses never mark cached results current or enqueue them in a mixed selection", async () => {
  const source = fs.readFileSync(path.join(__dirname,"../web/src/resources.js"),"utf8");
  const packs = [
    { id:"A", installed:true, sourceSequence:"1", updateError:"offline", upstreamSourceSequence:"2", updateAvailable:true },
    { id:"B", installed:true, sourceSequence:"2", updateStatus:"current" },
    { id:"C", installed:true, sourceSequence:"2", updateStatus:"upstream",updateAvailable:true },
    { id:"D", installed:true, sourceSequence:"2", updateStatus:"unknown" }
  ];
  const {context,state,notices} = inventoryFixture((url) => url === "/map-packs" ? {packs} :
    {generatedAt:"new",upstream:{checkedAt:"now"},updateChecks:[{id:"A",statusKind:"unknown",updateError:"offline"}]});
  await context.watchInventoryRefresh("old",{ previousCheck:"then" });
  assert.match(notices[0], /2 项版本未确认.*1 项检查失败/);
  assert.equal(context.updateState(packs[0]).label,"检查失败");
  assert.equal(context.updateState(packs[3]).label,"未检查");
  const rows = {};
  Object.assign(context,{$: (id) => rows[id] ??= {},formatDate:String,escapeHtml:String});
  vm.runInContext(source.slice(source.indexOf("function selectedUpdatePlan"),source.indexOf("async function createBulkJobs"))
    + source.slice(source.indexOf("function renderTasks"),source.indexOf("function render()")),context);
  state.selected = new Set(["A","B","C","D"]);
  assert.deepEqual(JSON.parse(JSON.stringify(context.selectedUpdatePlan())),{targets:["C"],current:1,unknown:2});
  context.renderTasks();
  assert.match(rows["#updateRows"].innerHTML,/检查失败/);
  assert.doesNotMatch(rows["#updateRows"].innerHTML,/最新/);
});

test("resource focus retains the target until the pending animation frame scrolls it into view", () => {
  const source = fs.readFileSync(path.join(__dirname,"../web/src/resources.js"),"utf8");
  for (const [view,attr] of [["catalog","data-catalog-pack"],["versions","data-pack-row"]]) {
    const state = { view, focusPackId: "demo-49" };
    let frame,scrolled;
    const context = vm.createContext({state, CSS:{escape:String}, requestAnimationFrame: fn=>{frame=fn;},
      document:{querySelector: selector=>({scrollIntoView: ()=>{scrolled=selector;}})},
      icons:noop,renderStorage:noop,renderNavigation:noop,renderVersions:noop,renderCatalog:noop,renderLocal:noop,renderTasks:noop});
    vm.runInContext(source.slice(source.indexOf("function render()"),source.indexOf("async function createJob(")),context);
    context.render();
    assert.equal(state.focusPackId,null);
    frame();
    assert.equal(scrolled,'[' + attr + '="demo-49"]');
  }
});
