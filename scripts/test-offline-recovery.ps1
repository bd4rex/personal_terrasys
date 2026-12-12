param(
  [string]$KitDirectory = "",
  [string]$RecoveryContext = $env:TERRASYS_RECOVERY_CONTEXT,
  [switch]$DataOnly
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'recovery-checks.ps1')
. (Join-Path $PSScriptRoot 'shared-index-support.ps1')
. (Join-Path $PSScriptRoot 'catalog-utils.ps1')
$contextArgs = @()
if ($RecoveryContext) { $contextArgs = @('--context', $RecoveryContext) }
. (Join-Path $PSScriptRoot 'recovery-images.ps1')

function Find-RecoveryKit([string]$Directory, [switch]$DataOnly) {
  foreach ($candidate in Get-ChildItem -LiteralPath $Directory -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending) {
    if ($candidate.Name.StartsWith('.') -or $candidate.Name.EndsWith('.failed')) { continue }
    try {
      $receipt = Get-Content -Raw -LiteralPath (Join-Path $candidate.FullName 'verification.json') | ConvertFrom-Json
      if ($receipt.schemaVersion -ne 2 -or $receipt.status -ne 'verified' -or -not $receipt.projectComplete) { continue }
      if (-not $DataOnly -and (-not $receipt.rebuildReady -or $receipt.capabilities -notcontains 'rebuild-ready')) { continue }
      $manifest = Join-Path $candidate.FullName 'manifest.json'
      if ($receipt.manifestSha256 -ne (Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash) { continue }
      $info = Get-Content -Raw -LiteralPath (Join-Path $candidate.FullName 'kit-info.json') | ConvertFrom-Json
      if ($info.advancedCapabilities -and (-not $info.nominatimIndexIncluded -or (-not $DataOnly -and -not $receipt.advancedReady))) { continue }
      return $candidate.FullName
    } catch { continue }
  }
}

function Assert-RecoveryCounts([string]$BackupPath, [object]$Counts) {
  $path = Join-Path $BackupPath 'counts.json'
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return }
  $snapshot = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
  foreach ($key in @('places', 'tracks', 'media', 'collections', 'referencePlaces')) {
    if (($snapshot.$key -isnot [int] -and $snapshot.$key -isnot [int64]) -or $snapshot.$key -ne $Counts.$key) {
      throw "Restored $key count differs from the backup snapshot."
    }
  }
}

function Assert-RecoveryPacks([object[]]$Expected, [object[]]$Actual) {
  $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($pack in $Expected) {
    if (-not $pack.id -or -not $ids.Add([string]$pack.id)) { throw 'Invalid region pack list in the kit.' }
  }
  foreach ($pack in $Actual) {
    if (-not $pack.sizeMatches -or -not $ids.Remove([string]$pack.id)) {
      throw "Restored region pack is incomplete or unexpected: $($pack.id)"
    }
  }
  if ($ids.Count) { throw "Missing archived region pack(s): $($ids -join ', ')" }
}

function Get-DrillTileUrl([object]$Point) {
  $latitude = [math]::Max(-85.05112878, [math]::Min(85.05112878, [double]$Point.lat))
  $rad = $latitude * [math]::PI / 180
  $x = [math]::Min(255, [math]::Floor(([double]$Point.lon + 180) / 360 * 256))
  $y = [math]::Min(255, [math]::Max(0, [math]::Floor((1 - [math]::Log([math]::Tan($rad) + 1 / [math]::Cos($rad)) / [math]::PI) * 128)))
  return "http://osm-carto/tile/8/$x/$y.png"
}

function Assert-DrillOverlay([object]$Response, [string]$ManifestPath, [string]$Field) {
  $manifest = Get-Content -Raw -Encoding UTF8 -LiteralPath $ManifestPath | ConvertFrom-Json
  if ($Response.type -ne 'FeatureCollection' -or $Response.features -isnot [array] -or
      $Response.properties.status -eq 'not-installed' -or $null -eq $manifest.$Field -or
      $Response.features.Count -ne [int64]$manifest.$Field) {
    throw "Recovered overlay does not match its archive: $ManifestPath"
  }
}

if (-not $KitDirectory) {
  $KitDirectory = Find-RecoveryKit -Directory (Join-Path $root 'offline-kit') -DataOnly:$DataOnly
}
if (-not $KitDirectory) { throw 'No eligible kit with a current verification receipt. Reverify or create an offline kit first.' }

$kit = (Resolve-Path -LiteralPath $KitDirectory).Path.TrimEnd('\')
$payload = Join-Path $kit "payload\TerraSys"
$kitInfo = Get-Content -Raw -LiteralPath (Join-Path $kit "kit-info.json") | ConvertFrom-Json
$verification = & (Join-Path $PSScriptRoot "verify-offline-kit.ps1") -KitDirectory $kit -NoReceipt
if (-not $verification.ProjectComplete) { throw 'Refresh the offline project before running the recovery drill.' }
if (-not $DataOnly -and -not $verification.RebuildReady) { throw 'Full recovery requires a rebuild-ready kit with images.' }
$backup = Get-Item -LiteralPath (Join-Path $payload ("backups/" + $kitInfo.databaseBackup))
docker @contextArgs info *> $null
if ($LASTEXITCODE -ne 0) { throw "Docker Desktop is not running." }

$id = [guid]::NewGuid().ToString("N").Substring(0, 8)
$network = "terrasys-recovery-$id"
$volume = "terrasys_recovery_$id"
$nominatimVolume = "terrasys_recovery_nominatim_$id"
$cartoVolume = "terrasys_recovery_carto_$id"
$carto = "terrasys-recovery-carto-$id"
$postgres = "terrasys-recovery-postgis-$id"
$api = "terrasys-recovery-api-$id"
$martin = "terrasys-recovery-martin-$id"
$web = "terrasys-recovery-web-$id"
$nominatim = "terrasys-recovery-nominatim-$id"
$valhalla = "terrasys-recovery-valhalla-$id"
$kiwix = "terrasys-recovery-kiwix-$id"
$auditRoot = Join-Path $root "runtime\recovery-audit"
$work = Join-Path $auditRoot "work-$id"
$media = Join-Path $work "media"
$exports = Join-Path $work "exports"
$terrain = Join-Path $work "terrain-cache"
$maintenance = Join-Path $work "maintenance"

$bytes = New-Object byte[] 32
$rng = [Security.Cryptography.RandomNumberGenerator]::Create()
try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
$password = [Convert]::ToBase64String($bytes).Replace("+", "_").Replace("/", "-").TrimEnd("=")
$databaseUrl = "postgres://gis:$password@postgis:5432/terrasys"
$report = [ordered]@{
  schemaVersion = 4
  mode = if ($DataOnly) { 'data-only' } else { 'empty-engine' }
  recoveryContext = $RecoveryContext
  archiveLoaded = $false
  imageIds = $null
  runningImagesVerified = $false
  startedAt = (Get-Date).ToUniversalTime().ToString("o")
  kit = $kit
  kitId = $kitInfo.id
  backup = $backup.Name
  isolatedNetwork = $network
  networkInternal = $false
  success = $false
  counts = $null
  checks = [ordered]@{}
  error = $null
}
$caught = $null
$networkCreated = $false

function Assert-NativeSuccess([string]$Operation) {
  if ($LASTEXITCODE -ne 0) { throw "$Operation failed with exit code $LASTEXITCODE." }
}

function Get-ApiJson([string]$Container, [string]$Url, [string]$Operation) {
  # Windows PowerShell can leave apostrophes intact in encoded locality names.
  $code = "import json,sys,urllib.request; print(json.dumps(json.load(urllib.request.urlopen(sys.argv[1], timeout=45))))"
  $raw = docker @contextArgs exec $Container python -c $code $Url
  Assert-NativeSuccess $Operation
  return (($raw -join "`n") | ConvertFrom-Json)
}

function Post-ApiJson([string]$Container, [string]$Url, [string]$Json, [string]$Operation) {
  $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Json))
  $code = "import base64,json,urllib.request; d=base64.b64decode('$encoded'); r=urllib.request.Request('$Url',data=d,headers={'Content-Type':'application/json'}); print(json.dumps(json.load(urllib.request.urlopen(r,timeout=90))))"
  $raw = docker @contextArgs exec $Container python -c $code
  Assert-NativeSuccess $Operation
  return (($raw -join "`n") | ConvertFrom-Json)
}

function Get-DrillAddress([string]$Container, [object]$Point) {
  $base = 'http://127.0.0.1:8000'
  $reverse = Get-ApiJson $Container "$base/reverse?longitude=$($Point.lon)&latitude=$($Point.lat)" 'Checking reverse geocoding'
  if (-not $reverse.name) { throw 'Recovered reverse geocoder returned no name.' }
  # A reverse response can name a building that is not individually searchable.
  $address = $reverse.details.address
  $names = @($reverse.name, $Point.name, $address.city, $address.town, $address.village, $address.road, $reverse.subtitle) |
    Where-Object { $_ -and $_.Trim() -and $_.Length -le 200 } | Select-Object -Unique
  foreach ($name in $names) {
    $encoded = [uri]::EscapeDataString($name)
    $geocode = Get-ApiJson $Container "$base/geocode?q=$encoded&limit=5" 'Checking restored geocoder'
    if ($geocode.results -is [array] -and $geocode.results.Count -gt 0) {
      return @{ query = $encoded; results = $geocode.results }
    }
  }
  throw "Recovered geocoder returned no result for region $($Point.id)."
}

try {
  $images = Initialize-TerraSysRecoveryImages -Kit $kit -Info $kitInfo -Verification $verification -ContextArgs $contextArgs -DataOnly:$DataOnly
  if (-not $DataOnly) {
    $report.archiveLoaded = $true
    $report.imageIds = $images
  }
  New-Item -ItemType Directory -Force -Path $media, $exports, $terrain, $maintenance | Out-Null
  $preferences = Join-Path $payload 'data/maintenance/map-pack-state.json'
  if (Test-Path -LiteralPath $preferences) { Copy-Item -LiteralPath $preferences -Destination $maintenance }
  if (Test-Path -LiteralPath (Join-Path $backup.FullName "media")) {
    Get-ChildItem -LiteralPath (Join-Path $backup.FullName "media") -Force |
      Copy-Item -Destination $media -Recurse -Force
  }
  docker @contextArgs network create --internal $network | Out-Null
  Assert-NativeSuccess "Creating the isolated recovery network"
  $networkCreated = $true
  docker @contextArgs volume create $volume | Out-Null
  Assert-NativeSuccess "Creating the temporary database volume"
  if ($kitInfo.advancedCapabilities) {
    docker @contextArgs volume create $nominatimVolume | Out-Null
    Assert-NativeSuccess "Creating the temporary Nominatim volume"
  }
  $report.networkInternal = ((docker @contextArgs network inspect $network --format '{{.Internal}}') -join "").Trim() -eq "true"
  if (-not $report.networkInternal) { throw "Recovery network is not internal." }

  docker @contextArgs run --pull=never -d --name $postgres --network $network --network-alias postgis `
    -e "POSTGRES_DB=postgres" -e "POSTGRES_USER=gis" -e "POSTGRES_PASSWORD=$password" `
    -v "${volume}:/var/lib/postgresql/data" `
    $images.postgis | Out-Null
  Assert-NativeSuccess "Starting isolated PostGIS"
  $databaseReady = $false
  for ($attempt = 0; $attempt -lt 60; $attempt++) {
    # The entrypoint's temporary server is Unix-socket-only; TCP proves init completed.
    $probeErrorAction = $ErrorActionPreference
    $ErrorActionPreference = "SilentlyContinue"
    docker @contextArgs exec $postgres pg_isready -h 127.0.0.1 -U gis -d postgres *> $null
    $probeExitCode = $LASTEXITCODE
    $ErrorActionPreference = $probeErrorAction
    if ($probeExitCode -eq 0) { $databaseReady = $true; break }
    Start-Sleep -Seconds 1
  }
  if (-not $databaseReady) { throw "Isolated PostGIS did not become ready." }
  docker @contextArgs exec $postgres createdb -U gis -O gis -T template_postgis terrasys
  Assert-NativeSuccess "Creating the isolated recovery database"

  $dump = Join-Path $backup.FullName "terrasys.dump"
  if (-not (Test-Path -LiteralPath $dump -PathType Leaf)) { $dump = Join-Path $backup.FullName "personal_gis.dump" }
  docker @contextArgs cp $dump "${postgres}:/tmp/terrasys.dump"
  Assert-NativeSuccess "Copying the recovery dump"
  docker @contextArgs exec $postgres pg_restore -U gis -d terrasys --single-transaction --clean --if-exists --no-owner /tmp/terrasys.dump | Out-Host
  Assert-NativeSuccess "Restoring the recovery dump"
  docker @contextArgs exec $postgres rm -f /tmp/terrasys.dump
  Assert-NativeSuccess "Removing the temporary recovery dump"

  $mediaVerified = Assert-TerraSysRestoredMedia -Container $postgres -MediaRoot $media -ContextArgs $contextArgs

  $countSql = "SELECT (SELECT count(*) FROM app.places),(SELECT count(*) FROM app.tracks),(SELECT count(*) FROM app.media),(SELECT count(*) FROM app.reference_places),(SELECT count(*) FROM app.collections),(SELECT count(*) FROM public.app_schema_migrations);"
  $countText = ((docker @contextArgs exec $postgres psql -U gis -d terrasys -At -F '|' -c $countSql) -join "").Trim()
  Assert-NativeSuccess "Counting restored records"
  $values = $countText.Split('|')
  if ($countText -notmatch '^\d+(\|\d+){5}$') { throw "Restored count query returned an unexpected result: $countText" }
  $report.counts = [ordered]@{
    places = [int64]$values[0]
    tracks = [int64]$values[1]
    media = [int64]$values[2]
    referencePlaces = [int64]$values[3]
    collections = [int64]$values[4]
    migrations = [int64]$values[5]
  }
  Assert-RecoveryCounts -BackupPath $backup.FullName -Counts $report.counts

  $advancedReady = $false
  if ($kitInfo.advancedCapabilities) {
    if (-not $kitInfo.nominatimIndexIncluded) { throw "Advanced recovery kit has no Nominatim index snapshot." }
    $nominatimArchive = Join-Path $kit ([string]$kitInfo.nominatimIndexArchive).Replace('/', '\')
    $dockerRoot = Join-Path $kit "docker"
    docker @contextArgs run --pull=never --network $network --rm -v "${nominatimVolume}:/target" -v "${dockerRoot}:/backup:ro" `
      $images.postgis `
      tar -C /target -xzf "/backup/$([IO.Path]::GetFileName($nominatimArchive))"
    Assert-NativeSuccess "Restoring the isolated Nominatim volume"

    if ($kitInfo.osmCartoIncluded) {
      $cartoName = [IO.Path]::GetFileName([string]$kitInfo.osmCartoArchive)
      docker @contextArgs volume create $cartoVolume | Out-Null
      Assert-NativeSuccess 'Creating temporary Carto volume'
      docker @contextArgs run --pull=never --network $network --rm -v "${cartoVolume}:/target" -v "${dockerRoot}:/backup:ro" `
        $images.postgis tar -C /target -xzf "/backup/$cartoName"
      Assert-NativeSuccess 'Restoring isolated Carto volume'
      $apache = Join-Path $payload 'services/osm-carto-apache.conf'
      docker @contextArgs run --pull=never -d --name $carto --network $network --network-alias osm-carto --shm-size 1g `
        -v "${cartoVolume}:/data/database/" -v "${apache}:/etc/apache2/sites-available/000-default.conf:ro" $images.osmCarto run | Out-Null
      Assert-NativeSuccess 'Starting isolated Carto'
    }
    $coreRoot = Join-Path $payload "raw\osm\china"
    docker @contextArgs run --pull=never -d --name $nominatim --network $network --network-alias nominatim `
      -e "PBF_PATH=/data/terrasys-core-latest.osm.pbf" -e "UPDATE_MODE=none" -e "FREEZE=true" `
      -e "IMPORT_STYLE=extratags" -e "THREADS=2" -e "GUNICORN_WORKERS=2" `
      -e "NOMINATIM_PASSWORD=$password" -e "TZ=Asia/Shanghai" `
      -v "${nominatimVolume}:/var/lib/postgresql/16/main" -v "${coreRoot}:/data:ro" `
      $images.nominatim | Out-Null
    Assert-NativeSuccess "Starting isolated Nominatim"

    $routingRoot = Join-Path $payload "products\routing\valhalla"
    $routingElevation = Join-Path $payload "products\elevation"
    $routingWork = Join-Path $work "valhalla"
    New-Item -ItemType Directory -Force -Path $routingWork | Out-Null
    foreach ($name in @(
      "terrasys-core-latest.osm.pbf", "valhalla_tiles.tar", "valhalla.json", "file_hashes.txt",
      "admins.sqlite", "timezones.sqlite", "default_speeds.json"
    )) {
      Copy-Item -LiteralPath (Join-Path $routingRoot $name) -Destination (Join-Path $routingWork $name) -Force
    }
    docker @contextArgs run --pull=never -d --name $valhalla --network $network --network-alias valhalla `
      -e "use_tiles_ignore_pbf=True" -e "force_rebuild=False" -e "build_elevation=True" `
      -e "build_admins=True" -e "build_time_zones=True" -e "build_tar=True" -e "server_threads=2" `
      -v "${routingWork}:/custom_files" -v "${routingElevation}:/custom_files/elevation_data:ro" `
      $images.valhalla | Out-Null
    Assert-NativeSuccess "Starting isolated Valhalla"

    $encyclopediaRoot = Join-Path $payload "products\encyclopedia"
    $wikipediaFile = Get-Item -LiteralPath (Join-Path $encyclopediaRoot 'wikipedia_zh_all_mini_2026-05.zim')
    $wikivoyageFile = Get-Item -LiteralPath (Join-Path $encyclopediaRoot 'wikivoyage_zh_all_maxi_2026-06.zim')
    if ($wikipediaFile.Length -lt 1 -or $wikivoyageFile.Length -lt 1) { throw "Recovered Kiwix archives are incomplete." }
    docker @contextArgs run --pull=never -d --name $kiwix --network $network --network-alias kiwix `
      -e "PORT=8080" -v "${encyclopediaRoot}:/data:ro" `
      $images.kiwix `
      --urlRootLocation=/wiki --blockexternal $wikipediaFile.Name $wikivoyageFile.Name | Out-Null
    Assert-NativeSuccess "Starting isolated Kiwix"

    $advancedReady = $false
    for ($attempt = 0; $attempt -lt 120; $attempt++) {
      $probeErrorAction = $ErrorActionPreference
      $ErrorActionPreference = "SilentlyContinue"
      docker @contextArgs exec $nominatim curl -fsS http://127.0.0.1:8080/status *> $null
      $nominatimReady = $LASTEXITCODE -eq 0
      docker @contextArgs exec $valhalla curl -fsS http://127.0.0.1:8002/status *> $null
      $valhallaReady = $LASTEXITCODE -eq 0
      docker @contextArgs exec $kiwix wget -q --spider http://127.0.0.1:8080/wiki/ *> $null
      $kiwixReady = $LASTEXITCODE -eq 0
      $ErrorActionPreference = $probeErrorAction
      if ($nominatimReady -and $valhallaReady -and $kiwixReady) { $advancedReady = $true; break }
      Start-Sleep -Seconds 1
    }
    if (-not $advancedReady) { throw "One or more isolated advanced services did not become ready." }
    Register-TerraSysSharedIndexes -Root $payload -Maintenance $maintenance -Routing $routingWork `
      -Nominatim $nominatim -Valhalla $valhalla -Volume $nominatimVolume -ContextArgs $contextArgs
    $registered = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $maintenance 'shared-index-state.json') | ConvertFrom-Json
    $sample = $registered.probes | Select-Object -First 1
    if (-not $sample -or $sample.id -notin @($kitInfo.regionPacks.id)) { throw 'No verified regional route probe available.' }
  }

  $catalogPath = Join-Path $payload "web\config\map-catalog.json"
  $regionCatalogPath = Join-Path $payload "web\config\region-catalog.json"
  $worldCatalogPath = Join-Path $payload "web\config\world-region-catalog.json"
  $tileRoot = Join-Path $payload "products\tiles\pmtiles"
  $statePath = Join-Path $payload "raw\osm\china\china.state.txt"
  $osmRoot = Join-Path $payload "raw\osm"
  $routingResources = Join-Path $payload "products\routing"
  $encyclopediaResources = Join-Path $payload "products\encyclopedia"
  $weatherResources = Join-Path $payload "products\weather"
  $nauticalResources = Join-Path $payload "products\nautical"
  $overviewResources = Join-Path $payload "web\assets\overview"
  $webResources = Join-Path $payload "web"
  $advancedApiArgs = @()
  if ($kitInfo.advancedCapabilities) {
    $capabilityManifestPath = Join-Path $payload "raw\osm\china\terrasys-core.manifest.json"
    $elevationRoot = Join-Path $payload "products\elevation"
    $advancedApiArgs = @(
      "-e", "CAPABILITY_MANIFEST_PATH=/data/terrasys-core.manifest.json",
      "-e", "NOMINATIM_URL=http://nominatim:8080",
      "-e", "VALHALLA_URL=http://valhalla:8002",
      "-e", "KIWIX_URL=http://kiwix:8080",
      "-e", "ELEVATION_ROOT=/data/elevation",
      "-v", "${capabilityManifestPath}:/data/terrasys-core.manifest.json:ro",
      "-v", "${elevationRoot}:/data/elevation:ro"
    )
  }
  $apiUserArgs = @()
  if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    $apiUserArgs = @('--user', ((& id -u).Trim() + ':' + (& id -g).Trim()))
  }
  docker @contextArgs run --pull=never -d --name $api --network $network --network-alias api @apiUserArgs `
    -e "DATABASE_URL=$databaseUrl" -e "MEDIA_ROOT=/data/media" -e "EXPORT_ROOT=/data/exports" `
    -e "BACKUP_ROOT=/data/backups" -e "MAP_CATALOG_PATH=/data/map-catalog.json" `
    -e "REGION_CATALOG_PATH=/data/region-catalog.json" -e "WORLD_REGION_CATALOG_PATH=/data/world-region-catalog.json" `
    -e "MAP_PACK_ROOT=/data/map-packs" -e "OSM_STATE_PATH=/data/china.state.txt" -e "OSM_ROOT=/data/osm-resources" `
    -e "WORLD_REGION_SOURCE_OVERRIDES_PATH=/data/web-resources/config/world-region-source-overrides.json" `
    -e "OSM_RESOURCE_ROOT=/data/osm-resources" -e "ROUTING_RESOURCE_ROOT=/data/routing-resources" `
    -e "ENCYCLOPEDIA_RESOURCE_ROOT=/data/encyclopedia-resources" -e "WEB_RESOURCE_ROOT=/data/web-resources" `
    -e "WEATHER_RESOURCE_ROOT=/data/weather-resources" -e "NAUTICAL_RESOURCE_ROOT=/data/nautical-resources" `
    -e "OVERVIEW_RESOURCE_ROOT=/data/overview-resources" -e "MAINTENANCE_ROOT=/data/maintenance" `
    @advancedApiArgs `
    -v "${media}:/data/media" -v "${exports}:/data/exports" -v "${terrain}:/data/terrain-cache" `
    -v "$($backup.Parent.FullName):/data/backups:ro" -v "${catalogPath}:/data/map-catalog.json:ro" `
    -v "${regionCatalogPath}:/data/region-catalog.json:ro" -v "${worldCatalogPath}:/data/world-region-catalog.json:ro" `
    -v "${osmRoot}:/data/osm-resources:ro" -v "${routingResources}:/data/routing-resources:ro" `
    -v "${encyclopediaResources}:/data/encyclopedia-resources:ro" -v "${webResources}:/data/web-resources:ro" `
    -v "${weatherResources}:/data/weather-resources:ro" -v "${nauticalResources}:/data/nautical-resources:ro" `
    -v "${overviewResources}:/data/overview-resources:ro" -v "${maintenance}:/data/maintenance" `
    -v "${tileRoot}:/data/map-packs:ro" -v "${statePath}:/data/china.state.txt:ro" $images.api | Out-Null
  Assert-NativeSuccess "Starting isolated API"
  $apiReady = $false
  for ($attempt = 0; $attempt -lt 60; $attempt++) {
    $probeErrorAction = $ErrorActionPreference
    $ErrorActionPreference = "SilentlyContinue"
    docker @contextArgs exec $api python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=3)" *> $null
    $probeExitCode = $LASTEXITCODE
    $ErrorActionPreference = $probeErrorAction
    if ($probeExitCode -eq 0) { $apiReady = $true; break }
    Start-Sleep -Seconds 1
  }
  if (-not $apiReady) {
    $report.checks.apiStartupLogs = ((docker @contextArgs logs $api 2>&1 | Select-Object -Last 80) -join "`n")
    throw "Isolated API did not become ready."
  }

  $cartoReady = $false
  if ($kitInfo.advancedCapabilities -and $kitInfo.osmCartoIncluded) {
    $tileUrl = Get-DrillTileUrl $sample
    $probe = "import urllib.request; from PIL import Image; from io import BytesIO; im=Image.open(BytesIO(urllib.request.urlopen('$tileUrl',timeout=30).read())); im.load(); assert im.format=='PNG' and im.size==(256,256)"
    for ($attempt = 0; $attempt -lt 30; $attempt++) {
      docker @contextArgs exec $api python -c $probe *> $null
      if ($LASTEXITCODE -eq 0) { $cartoReady = $true; break }
      Start-Sleep -Seconds 2
    }
    if (-not $cartoReady) { throw 'Restored Carto did not render a valid PNG tile.' }
  }
  $health = Get-ApiJson $api "http://127.0.0.1:8000/health" "Checking isolated API health"
  $status = Get-ApiJson $api "http://127.0.0.1:8000/status" "Checking isolated API status"
  $packStatus = Get-ApiJson $api "http://127.0.0.1:8000/map-packs" "Checking isolated region packs"
  # An empty recovery engine has no previous inventory. The API builds it
  # asynchronously and initially returns an empty set of update checks.
  for ($attempt = 0; $attempt -lt 150; $attempt++) {
    $resources = Get-ApiJson $api "http://127.0.0.1:8000/resources?cached=true" "Checking isolated resource inventory"
    if ($resources.cache.state -ne 'building') { break }
    Start-Sleep -Seconds 2
  }
  if ($resources.cache.state -eq 'building') { throw 'Recovery inventory did not finish building.' }
  $weather = Get-ApiJson $api "http://127.0.0.1:8000/weather" "Checking isolated weather snapshot"
  $nauticalData = Get-ApiJson $api "http://127.0.0.1:8000/nautical" "Checking isolated nautical reference"
  Assert-DrillOverlay $weather (Join-Path $weatherResources 'weather.manifest.json') 'locations'
  Assert-DrillOverlay $nauticalData (Join-Path $nauticalResources 'nautical.manifest.json') 'features'
  $installedPacks = @($packStatus.packs | Where-Object { $_.installed })
  Assert-RecoveryPacks -Expected $kitInfo.regionPacks -Actual $installedPacks
  $capabilities = $null
  $geocode = $null
  $elevation = $null
  $route = $null
  $searchQuery = $null
  if ($kitInfo.advancedCapabilities) {
    $capabilities = Get-ApiJson $api "http://127.0.0.1:8000/capabilities" "Checking isolated advanced capabilities"
    foreach ($service in @("geocoder", "routing", "elevation", "encyclopedia")) {
      if (-not $capabilities.services.$service.available) { throw "Recovered capability '$service' is unavailable." }
    }
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
      try {
        $geocode = Get-DrillAddress $api $sample
        break
      }
      catch {
        if ($attempt -eq 4) { throw }
        Start-Sleep -Seconds 3
      }
    }
    $searchQuery = $geocode.query
    $grid = Get-TerraSysElevationProbe -Root $elevationRoot
    $elevation = Get-ApiJson $api "http://127.0.0.1:8000/elevation?longitude=$($grid.lon)&latitude=$($grid.lat)" "Checking restored elevation"
    if ($null -eq $elevation.elevation_m) { throw 'Recovered elevation sample is missing.' }
    $routeJson = @{
      costing = "auto"
      locations = @(
        @{ longitude = $sample.lon; latitude = $sample.lat },
        @{ longitude = $sample.endLon; latitude = $sample.endLat }
      )
    } | ConvertTo-Json -Depth 5 -Compress
    $route = Post-ApiJson $api "http://127.0.0.1:8000/route" $routeJson "Checking restored routing"
    if (@($route.geometry.coordinates).Count -lt 2 -or @($route.profile).Count -lt 2) {
      throw "Recovered route geometry or elevation profile is incomplete."
    }
  } elseif ($report.counts.referencePlaces + $report.counts.places + $report.counts.tracks -gt 0) {
    # Keep the sample independent of the Windows console code page.
    $sql = "SELECT encode(convert_to(left(trim(term),100),'UTF8'),'base64') FROM (SELECT search_text AS term FROM app.reference_places UNION ALL SELECT name FROM app.places UNION ALL SELECT name FROM app.tracks) AS samples WHERE trim(term) <> '' LIMIT 1"
    $encodedTerm = docker @contextArgs exec $postgres psql -X -qAt -v ON_ERROR_STOP=1 -U gis -d terrasys -c $sql
    Assert-NativeSuccess 'Selecting a restored search sample'
    if ($encodedTerm) {
      $term = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($encodedTerm -join '')))
      $searchQuery = [uri]::EscapeDataString($term.Trim())
    }
  }
  # With an empty private and reference database, verify the response shape only.
  $query = if ($searchQuery) { $searchQuery } else { 'terrasys' }
  $search = Get-ApiJson $api "http://127.0.0.1:8000/search?q=$query&limit=5" "Checking restored search"
  if ($search.results -isnot [array] -or ($searchQuery -and $search.results.Count -eq 0)) {
    throw 'Recovered search does not match the restored sample.'
  }
  $exportCode = "import json,urllib.request; d=json.load(urllib.request.urlopen('http://127.0.0.1:8000/export/geojson', timeout=15)); print(json.dumps({'type':d.get('type'),'features':len(d.get('features',[]))}))"
  $exportRaw = docker @contextArgs exec $api python -c $exportCode
  Assert-NativeSuccess "Checking restored GeoJSON export"
  $export = (($exportRaw -join "`n") | ConvertFrom-Json)
  $mediaCode = "import json,urllib.request; m=json.load(urllib.request.urlopen('http://127.0.0.1:8000/media', timeout=8)); n=len(urllib.request.urlopen('http://127.0.0.1:8000/media/'+m[0]['id']+'/content', timeout=8).read(16)) if m else 0; print(json.dumps({'records':len(m),'firstFileBytesRead':n}))"
  $mediaRaw = docker @contextArgs exec $api python -c $mediaCode
  Assert-NativeSuccess "Checking restored media"
  $mediaCheck = (($mediaRaw -join "`n") | ConvertFrom-Json)

  $martinConfig = Join-Path $payload "services\martin\config.yaml"
  docker @contextArgs run --pull=never -d --name $martin --network $network --network-alias martin `
    -e "DATABASE_URL=$databaseUrl" -v "${martinConfig}:/config/config.yaml:ro" `
    $images.martin --config /config/config.yaml | Out-Null
  Assert-NativeSuccess "Starting isolated Martin"
  $martinReady = $false
  for ($attempt = 0; $attempt -lt 60; $attempt++) {
    $probeErrorAction = $ErrorActionPreference
    $ErrorActionPreference = "SilentlyContinue"
    $catalogRaw = docker @contextArgs exec $martin wget -qO- http://127.0.0.1:3000/catalog 2>$null
    $probeExitCode = $LASTEXITCODE
    $ErrorActionPreference = $probeErrorAction
    if ($probeExitCode -eq 0) { $martinReady = $true; break }
    Start-Sleep -Seconds 1
  }
  if (-not $martinReady) { throw "Isolated Martin did not become ready." }
  $catalog = (($catalogRaw -join "`n") | ConvertFrom-Json)
  $martinSources = @($catalog.tiles.PSObject.Properties).Count
  if ($martinSources -lt 2) { throw "Martin published fewer than two personal-data sources." }

  $webRoot = Join-Path $payload "web"
  $nginxConfig = Join-Path $payload "services\nginx\default.conf"
  docker @contextArgs run --pull=never -d --name $web --network $network --network-alias web `
    -v "${webRoot}:/usr/share/nginx/html:ro" -v "${tileRoot}:/srv/pmtiles:ro" `
    -v "${nginxConfig}:/etc/nginx/conf.d/default.conf:ro" `
    $images.nginx | Out-Null
  Assert-NativeSuccess "Starting isolated web service"
  $webReady = $false
  for ($attempt = 0; $attempt -lt 30; $attempt++) {
    $probeErrorAction = $ErrorActionPreference
    $ErrorActionPreference = "SilentlyContinue"
    $webHealth = docker @contextArgs exec $web wget -qO- http://127.0.0.1/healthz 2>$null
    $probeExitCode = $LASTEXITCODE
    $ErrorActionPreference = $probeErrorAction
    if ($probeExitCode -eq 0) { $webReady = $true; break }
    Start-Sleep -Seconds 1
  }
  if (-not $webReady -or (($webHealth -join "").Trim() -ne "ok")) { throw "Isolated web service did not become ready." }
  $proxyHealthRaw = docker @contextArgs exec $web wget -qO- http://127.0.0.1/api/health
  Assert-NativeSuccess "Checking the isolated API proxy"
  $proxyHealth = (($proxyHealthRaw -join "`n") | ConvertFrom-Json)
  $proxyCatalogRaw = docker @contextArgs exec $web wget -qO- http://127.0.0.1/martin/catalog
  Assert-NativeSuccess "Checking the isolated Martin proxy"
  $proxyCatalog = (($proxyCatalogRaw -join "`n") | ConvertFrom-Json)
  $wikiAvailable = $false
  if ($kitInfo.advancedCapabilities) {
    $wikiRaw = docker @contextArgs exec $web wget -qO- 'http://127.0.0.1/wiki/catalog/v2/entries?count=-1'
    Assert-NativeSuccess "Checking the isolated encyclopedia proxy"
    $wikiAvailable = ($wikiRaw -join "`n") -match '<name>wikipedia_zh_all</name>'
    $travelAvailable = ($wikiRaw -join "`n") -match '<name>wikivoyage_zh_all</name>'
    if (-not $wikiAvailable -or -not $travelAvailable) { throw "Recovered knowledge proxy returned unexpected content." }
  }

  $pmtilesHeaders = [ordered]@{}
  foreach ($pack in $installedPacks) {
    $pmtiles = Join-Path $tileRoot ([IO.Path]::GetFileName([string]$pack.url))
    $manifest = Get-Content -Raw -LiteralPath (Join-Path $tileRoot ([IO.Path]::GetFileName([string]$pack.manifestUrl))) | ConvertFrom-Json
    $details = if ($manifest.details.file) { Join-Path $tileRoot ([IO.Path]::GetFileName([string]$manifest.details.file)) } else { $null }
    if (-not $details -or -not (Test-Path -LiteralPath $details -PathType Leaf)) {
      throw "Rich-detail PMTiles is missing from the recovery kit for $($pack.id)."
    }
    foreach ($archive in @($pmtiles, $details)) {
      $stream = [IO.File]::OpenRead($archive)
      try {
        $headerBytes = New-Object byte[] 7
        $read = $stream.Read($headerBytes, 0, 7)
      }
      finally { $stream.Dispose() }
      $pmtilesHeader = [Text.Encoding]::ASCII.GetString($headerBytes, 0, $read)
      if ($pmtilesHeader -ne "PMTiles") { throw "PMTiles archive header is invalid: $archive" }
    }
    $pmtilesHeaders[$pack.id] = "PMTiles+details"
  }

  docker @contextArgs exec $api python -c "import socket,sys; s=socket.socket(); s.settimeout(2); r=s.connect_ex(('1.1.1.1',443)); s.close(); sys.exit(0 if r != 0 else 1)" *> $null
  Assert-NativeSuccess "Proving the recovery network has no external route"

  $report.checks = [ordered]@{
    postgis = $health.postgis
    apiStatus = $status.status
    apiCountsMatch = ($status.places -eq $report.counts.places -and $status.tracks -eq $report.counts.tracks -and
      $status.media -eq $report.counts.media -and $status.reference_places -eq $report.counts.referencePlaces)
    searchResults = @($search.results).Count
    exportFeatures = [int64]$export.features
    mediaRecords = [int64]$mediaCheck.records
    mediaFilesVerified = $mediaVerified
    mediaFirstFileBytesRead = [int64]$mediaCheck.firstFileBytesRead
    martinSources = $martinSources
    webHealth = (($webHealth -join "").Trim())
    webApiProxy = $proxyHealth.status
    webMartinSources = @($proxyCatalog.tiles.PSObject.Properties).Count
    regionPacks = $installedPacks.Count
    mapPackCatalog = [int]$resources.summary.mapPackCount
    updateChecks = @($resources.updateChecks).Count
    weatherLocations = @($weather.features).Count
    nauticalFeatures = @($nauticalData.features).Count
    pmtilesHeaders = $pmtilesHeaders
    advancedServices = if ($kitInfo.advancedCapabilities) { [ordered]@{
      probePackId = $sample.id
      cartoTile = $cartoReady
      geocoder = [bool]$capabilities.services.geocoder.available
      geocodeResults = @($geocode.results).Count
      routing = [bool]$capabilities.services.routing.available
      routePoints = @($route.geometry.coordinates).Count
      elevationMeters = $elevation.elevation_m
      encyclopedia = $wikiAvailable
      travelGuide = $travelAvailable
    }} else { $null }
    externalRouteBlocked = $true
  }
  if (-not $report.checks.apiCountsMatch -or $export.type -ne 'FeatureCollection' -or
      $export.features -ne ($report.counts.places + $report.counts.tracks) -or $mediaCheck.records -ne $report.counts.media -or
      ($report.counts.media -gt 0 -and $report.checks.mediaFirstFileBytesRead -lt 1) -or
      $report.checks.mapPackCatalog -ne @($packStatus.packs).Count -or $report.checks.updateChecks -lt 8 -or
      $report.checks.weatherLocations -lt 1) {
    throw "Restored API data checks did not pass."
  }
  if (-not $DataOnly) {
    $started = @{postgis=$postgres; api=$api; martin=$martin; nginx=$web}
    if ($kitInfo.advancedCapabilities) {
      $started.nominatim = $nominatim
      $started.valhalla = $valhalla
      $started.kiwix = $kiwix
      $started.osmCarto = $carto
    }
    foreach ($key in $started.Keys) {
      Assert-TerraSysRecoveryContainer -Name $started[$key] -ExpectedId $images.$key -ContextArgs $contextArgs
    }
    $report.runningImagesVerified = $true
  }
  $report.success = $true
}
catch {
  $caught = $_
  $report.error = $_.Exception.Message
}
finally {
  $cleanupErrorAction = $ErrorActionPreference
  $ErrorActionPreference = "SilentlyContinue"
  if ($networkCreated) {
    foreach ($container in @($web, $martin, $api, $kiwix, $valhalla, $nominatim, $carto, $postgres)) {
      docker @contextArgs rm -f $container *> $null
    }
    docker @contextArgs volume rm -f $volume *> $null
    docker @contextArgs volume rm -f $nominatimVolume *> $null
    docker @contextArgs volume rm -f $cartoVolume *> $null
    docker @contextArgs network rm $network *> $null
  }
  $ErrorActionPreference = $cleanupErrorAction
  $report.completedAt = (Get-Date).ToUniversalTime().ToString("o")
  New-Item -ItemType Directory -Force -Path $auditRoot | Out-Null
  $reportPath = Join-Path $auditRoot ((Get-Date -Format "yyyyMMdd-HHmmss") + "-$id.json")
  $report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $reportPath -Encoding UTF8
  $workFull = [IO.Path]::GetFullPath($work)
  $auditFull = [IO.Path]::GetFullPath($auditRoot).TrimEnd([char[]]@('\', '/'))
  if (Test-Path -LiteralPath $workFull) {
    if ([IO.Path]::GetDirectoryName($workFull) -cne $auditFull -or [IO.Path]::GetFileName($workFull) -ne "work-$id") {
      throw "Refusing to remove recovery work outside $auditFull"
    }
    Remove-Item -LiteralPath $workFull -Recurse -Force
  }
}

if ($caught) {
  Write-Host "Recovery audit report: $reportPath"
  throw $caught
}
Write-Host "Recovery drill passed ($($report.mode)): $reportPath"
$report | ConvertTo-Json -Depth 8
