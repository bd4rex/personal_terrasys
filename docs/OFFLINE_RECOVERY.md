# TerraSys Offline Recovery Guide

> English | [简体中文](OFFLINE_RECOVERY.zh-CN.md) · Snapshot `2026-08-03T23:12:23+08:00`

This guide is designed to remain usable when internet access and image registries are unavailable. Print a copy and keep it with the offline disk.

## What the kit contains

- the TerraSys application, scripts, documentation, browser libraries, glyphs, and sprites;
- the latest PostgreSQL and media backup;
- every installed catalogued PMTiles archive and provenance manifest;
- every installed pack's regional PBF, the China PBF/state, all member polygons, and cached Planetiler inputs;
- the shared capability PBF, Valhalla graph/elevation, verified Wikipedia and Wikivoyage ZIMs, and a consistent Nominatim index snapshot;
- the OSM Carto source provenance, rendered-tile cache, and a consistent OSM Carto database snapshot;
- the Natural Earth world overview and global downloadable-region catalog;
- pinned runtime, advanced-engine, map-build, Osmium, and browser-test Docker images;
- a SHA256 manifest covering every payload and image-archive file.

The kit does not include Windows or the Docker Desktop installer. Archive a tested Docker Desktop installer separately when preparing a fully disconnected replacement computer.

## Before an emergency

1. Keep two copies on different physical disks.
2. Run `verify-offline-kit.cmd` after copying a kit to another disk.
3. Run `test-offline-recovery.cmd` after creating a new kit.
4. Record the successful recovery report and kit ID on paper.
5. Protect the disk physically: the database backup can contain private locations, notes, tracks, and photos.

## Refresh, retention and recovery drills

A version 6 advanced kit includes a portable record of the shared source, Nominatim archive and Valhalla tile hashes. Refresh keeps that record and map preferences with the archived data. Full advanced recovery requires both database snapshots. If a database cannot stop cleanly or restart, creation fails. Retention preserves older capabilities missing from a newer kit. Reverify historical kits before relying on their receipts. Create a fresh snapshot to obtain validation evidence that a legacy kit lacks.

Use a fresh Docker engine for a new installation. The restore refuses existing TerraSys containers and an existing target PostGIS volume, even in a new directory. `-PrepareOnly -SkipImageLoad` extracts files without starting services. Startup verifies target mounts, map hashes, reverse geocoding and routes before registering local indexes. The full drill also renders a Carto PNG. Personal restore verifies every database photo reference before releasing the recovery journal. A mismatch triggers rollback to the safety checkpoint.

Refresh checks the original manifest and the selected personal backup before writing a candidate. Unchanged files keep their recorded hashes. The candidate must pass verification before replacing the original. If interrupted between renames, repeat refresh with the same path to restore the original directory. A newer kit that omits images cannot displace the last complete kit.

For a full drill, use an empty disposable Docker engine on the same host with access to the kit and audit directories at the same paths. Pass its context with `-RecoveryContext terrasys-drill` or set `TERRASYS_RECOVERY_CONTEXT`. Without a context override the drill checks the current engine and refuses a populated image store. It loads the archive, disables pulls, checks dependencies, verifies each restored photo against the database and compares running container IDs to the loaded images. The report records `mode=empty-engine`, `archiveLoaded` and `runningImagesVerified`. Temporary containers, volumes and network are removed. Imported images remain in the disposable engine.

Use `test-offline-recovery.cmd -DataOnly` with locally cached images to check a data snapshot separately. Its report records `mode=data-only`. This mode cannot certify a blank-machine restore. For older kits whose Docker references cannot be resolved after import, regenerate the image archive to record the local image IDs.

The drill uses the archived map list and regional probes. New personal backups capture `counts.json` in the same snapshot as the dump. One region, an empty personal database and an explicitly empty nautical layer are valid. A complete advanced kit needs both ZIM versions named by Compose, valid elevation grids, route files and both database volumes. Automatic selection and cleanup use version 3 verification receipts. Recheck historical receipts with the current verifier and refresh old scripts. Use extraction mode for a v5 advanced kit. Create a fresh full kit if index evidence is missing.

Before pruning, the verifier compares ZIM sizes and hashes with the download manifests, checks for usable elevation samples and compares the Carto and shared index inputs with enabled maps. Refresh retains the archived catalogs and source overrides. Keep a previously restored copy outside automatic retention before upgrading a historical kit. Kits with outdated scripts support extraction. Refresh the scripts and verify the kit before full recovery.

## Verify a kit

From the original TerraSys project:

```powershell
D:\TerraSys\verify-offline-kit.cmd -KitDirectory E:\TerraSys-OFFLINE\YYYYMMDD-HHMMSS
```

From inside the kit itself:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\verify-offline-kit.ps1 -KitDirectory .
```

Do not restore a kit when any checksum or size check fails.

## Restore on a replacement computer

Prerequisites: 64-bit Windows, Docker Desktop with Linux containers, and enough free space for the kit plus Docker images. The target directory must be empty.

```powershell
D:\TerraSys\restore-offline-kit.cmd `
  -KitDirectory E:\TerraSys-OFFLINE\YYYYMMDD-HHMMSS `
  -TargetDirectory D:\TerraSys-RESTORED
```

Use a dedicated shell without environment overrides for database passwords, ports, bind addresses, images, volumes or route rebuild settings. Recovery validates the resolved Compose configuration and uses its published Web port.

Recovery follows this sequence.

1. Verify the manifest and check the target resources. Copy only listed files and ignore residual host settings.
2. Verify loaded image IDs and write local image aliases with pulls disabled in `services/docker-compose.override.yml`. Keep this file and `data/restore-recovery/image-ids.json` for offline restarts and rebuilds.
3. Check the resolved Compose volumes and mounts. Start PostGIS alone, restore the personal database and verify every referenced photo.
4. Validate map hashes. For advanced kits, also restore the index volumes and check routes and reverse geocoding before starting the API and web service.
5. After health checks pass, release the recovery journal and start the worker.

If `data/restore-recovery/offline.json` remains, keep the kit and target intact. Resolve the failure and repeat the same command with `-Resume`. Recovery checks the target maps, immutable files, configuration and volume ownership. Replace damaged files from the same kit before retrying. Recovery skips a confirmed personal import.

For a standalone personal restore, keep the PostGIS container belonging to the current installation. The script checks the Compose project, working directory, container ID, database volume and media mount. After interruption, keep the original container and directories and use `restore-terrasys.ps1 -RecoverInterrupted`. If the checkpoint predates target identity checks or the container was replaced, automatic replay stops. Preserve the recovery directory and safety dump and verify the original database and media before proceeding.

Open `http://localhost:8080/` only after the health check succeeds.

## Manual checks after restore

1. Browse a region in the restored kit at overview and street zoom.
2. Zoom out to the local world overview, locate an uninstalled region, and confirm its offline package prompt appears without enabling the online map.
3. Open System, verify the installed region packs, then inspect an uninstalled catalog region without starting a download.
4. Search for a town in an installed region. Open one of the results.
5. Open a personal point and inspect its collections and photos.
6. Export personal GeoJSON from the System tab.
7. Import a small GPX file, then delete the temporary track.
8. Create a new backup on the replacement computer.
9. Search a complete address, reverse-check a map point, and plan one short car/walk route.
10. Enable terrain and emergency facilities, then open `/wiki/` while external networking is disabled.

The **OSM Standard** and **OpenFreeMap** source choices are expected to be unavailable or blank during a disconnected recovery. This is not an offline failure: the Natural Earth overview, installed PMTiles, personal data, local search/route indexes, terrain already owned on disk, and Kiwix content remain local. Offline expansion uses an already archived PBF or a restored kit; it does not rely on either online tile service.

## Restore without starting services

Use this when preparing files for inspection or when Docker is not yet available:

```powershell
D:\TerraSys\restore-offline-kit.cmd `
  -KitDirectory E:\TerraSys-OFFLINE\YYYYMMDD-HHMMSS `
  -TargetDirectory D:\TerraSys-RESTORED `
  -PrepareOnly `
  -SkipImageLoad
```

## Rebuild the regional map while offline

The kit includes the China PBF, province polygons, regional PBF, cached Planetiler supporting datasets, and required Docker images. In the restored project:

```powershell
D:\TerraSys-RESTORED\region-pack.cmd Build -PackId jiangsu
D:\TerraSys-RESTORED\region-pack.cmd Build -PackId anhui
D:\TerraSys-RESTORED\build-capability-source.cmd
D:\TerraSys-RESTORED\import-reference-search.cmd
D:\TerraSys-RESTORED\scripts\build-osm-carto.ps1
D:\TerraSys-RESTORED\health-check.cmd
```

Do not run `download-osm.cmd` or `download-web-assets.cmd` while disconnected; those commands intentionally contact upstream sources.

## Failure rules

- Never delete the only backup or PMTiles archive while diagnosing a restore.
- Never ignore a checksum mismatch.
- Keep the original offline disk read-only during recovery when possible.
- Restore into a new empty directory instead of overwriting an uncertain installation.
- If Docker images fail to load, preserve the kit and inspect disk health before trying another copy.
