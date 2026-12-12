# TerraSys test suite

> English | [简体中文](README.zh-CN.md)

This suite turns regressions found during the project's iterative development into a single reusable workflow. The machine-readable catalog is [`test-cases.json`](test-cases.json), and [`run-suite.ps1`](run-suite.ps1) is the automation entry point.

## Reliability checks

The static profile includes `index-reliability.ps1`, `map-boundaries.ps1`, `restore-boundaries.ps1` and `drill-validation.ps1`. They run the actual maintenance and recovery scripts against temporary files, simulated containers and controlled failures. The recovery profile additionally needs real archives and an isolated Docker engine. Windows CI exercises the recovery scripts under Windows PowerShell 5.1 as well as PowerShell 7.

The restore fixtures execute the real health script for both basic and advanced profiles. They simulate the Docker and HTTP calls. `test_map_consistency.py` adds concurrent map activation and renderer coverage checks. The dedicated PostGIS run also verifies collection update conflicts and track search at the antimeridian.

## Execution profiles

| Profile | When to use it | Coverage | Typical cost and dependencies |
| --- | --- | --- | --- |
| `static` | Every commit and GitHub PR | Repository contracts plus MCP, API transactions, frontend requests, cache, offline-kit and recovery failure regressions | Typically 1–3 minutes with Python test dependencies, Node.js and PowerShell 7. No running services required |
| `browser` | UI, map, or resource-console changes | `static`, health, main UI, resource console, world map, and performance regressions | Requires Docker and the running eight-service stack |
| `full` | API, resource lifecycle, data-model changes, or pre-release | `browser` plus the complete API and personal-data lifecycle | Creates temporary personal records and media; the script cleans them in `finally` |
| `recovery` | Backup, recovery, image, or migration changes | `full` plus an isolated offline-kit recovery drill | Highest cost; requires a complete generated offline kit |

Run these commands from the project directory:

```powershell
pwsh -NoProfile -File ./tests/run-suite.ps1 -Profile static
pwsh -NoProfile -File ./tests/run-suite.ps1 -Profile browser
pwsh -NoProfile -File ./tests/run-suite.ps1 -Profile full
pwsh -NoProfile -File ./tests/run-suite.ps1 -Profile recovery -RecoveryContext terrasys-drill
```

Every profile also runs deterministic reliability tests: standard MCP subprocesses, real FastAPI requests with transaction fixtures, delayed frontend responses, cache/AIS lifecycle, offline-project copying, and map/restore failure injection. These tests use temporary directories and mocked Docker commands; they do not operate the personal database or installed maps. Python 3.11+, Node.js 20+ and PowerShell 7 are required. Install `python -m pip install -r tests/requirements.txt` in a virtual environment, then pass its Python path through `-PythonExecutable` when needed.

Actual PostGIS tests only run with an explicit `TERRASYS_TEST_DATABASE_URL` pointing to an empty dedicated database named `terrasys_reliability_test`. Never use the personal database. CI provisions that disposable database in a separate Linux job; locally these SQL tests are reported as skipped when it is absent. All other reliability checks run without Docker.

Full recovery uses a separate empty Docker engine on the same host with the kit and work paths available for bind mounts. It loads the archive, disables pulls and checks image IDs. For a separate data-only drill with cached images, see the [recovery guide](../docs/OFFLINE_RECOVERY.md).

The browser profiles build `terrasys-ui-test:suite` and share the `terrasys-web` network namespace. Each browser container gets a 1 GiB shared memory limit for Chromium. Use `-SkipImageBuild` to reuse an existing image during repeated runs. Rebuild after changing a test or its baseline.

By default, Playwright uses a local Carto PNG for the OSM source and directs OpenFreeMap metadata to the installed world PMTiles archive. The map test checks PNG delivery, rendered vector features, and fallback when one or both providers fail. The offline UI and startup tests also use local vector metadata to avoid external requests during reload. Use `-Profile browser -LiveMapProviders` to exercise live public endpoints, or set `TERRASYS_LIVE_MAP_PROVIDERS=1` when running a browser script directly. Public provider timeouts can fail that run. The injected outages still apply.

## Regression coverage

The catalog groups the project's hard-won contracts into these areas:

- Repository and docs: parseable configuration, syntactically valid scripts, paired bilingual files, and valid relative links.
- Map packages and derivatives: all 34 Chinese province units and the global catalog are complete; every enabled region propagates into Carto, search, routing, elevation, weather, and nautical coverage with per-region source hashes.
- Personal data: places, tracks, collections, optimistic versions, GPX, GeoJSON, ZIP, media ownership, and orphan cleanup form a complete lifecycle.
- Map behavior: local Carto, regional PMTiles, world overview, and both online sources; network failure, Carto lag, coast/ocean/low-zoom false positives, and viewport movement have explicit regressions.
- Additional information layers: the no-key catalog, persistent enable/refresh settings, runtime status, normalized GeoJSON, cache, bounds, AIS decoding, P0/P1 entry, standalone management console, and retained contour control have unit and browser regressions.
- Global localization: country-polygon selection and Chinese prompts agree, while Taiwan-related packages, resource names, feature details, and world-overview layers consistently display `台湾省`.
- Performance: startup requests the package inventory once and compares DOM, canvas, and system-ready timings with a retained three-run median.
- Recovery: paths, sizes, and SHA256 values are verified before an isolated Docker network tests the database, maps, search, routing, knowledge services, personal data, and exports.

## Evidence and side effects

Playwright screenshots go to the gitignored `runtime/ui-smoke`, `runtime/resource-console-smoke`, and `runtime/information-layer-console-smoke` directories. The performance test prints current, baseline, and percentage-delta values. Recovery reports go to `runtime/recovery-audit`.

`tests/ui-smoke.cjs` intercepts `POST /api/maintenance/jobs` for the Jiangsu verification button. It checks the requested pack and action, then checks that the success notification shows the job label from the simulated HTTP 202 response. The `full` profile separately submits real verification jobs for every installed pack and waits for completion.

`scripts/smoke-test.ps1` creates temporary collections, places, tracks, media, and exports, then cleans them on success or failure. The `recovery` profile creates temporary isolated containers, a network, and volumes that the recovery script removes afterward.

## Maintenance rules

When fixing a regression, put the smallest stable assertion in the automation closest to the behavior and update `test-cases.json` in the same change. A new browser script must also be copied into `services/tools/ui-test/Dockerfile`; the `static` profile enforces that contract.

Refresh the performance baseline only after an intentional startup-path or test-environment change. Record at least three fresh browser contexts, retain the median, and keep the guardrail materially wider than normal variance so a single workstation fluctuation is not treated as a product regression.

Run at least `static` before every commit, `full` for runtime behavior, and `recovery` for recovery-material changes. GitHub Actions runs `static` automatically on pull requests and pushes to `main`.
