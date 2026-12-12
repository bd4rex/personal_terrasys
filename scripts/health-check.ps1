param([object]$RecoveryInfo, [string]$BaseUrl)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot 'recovery-checks.ps1')
$root = Split-Path -Parent $PSScriptRoot
$checks = [ordered]@{}
$envFile = Join-Path $root "services\.env"
$envContent = if (Test-Path -LiteralPath $envFile) { @(Get-Content $envFile) } else { @() }
$httpPortLine = $envContent | Where-Object { $_ -match '^TERRASYS_HTTP_PORT=' } | Select-Object -First 1
$httpPort = if ($httpPortLine) { $httpPortLine.Substring("TERRASYS_HTTP_PORT=".Length).Trim() } else { "8080" }
$bindAddressLine = $envContent | Where-Object { $_ -match '^TERRASYS_BIND_ADDRESS=' } | Select-Object -First 1
$bindAddress = if ($bindAddressLine) { $bindAddressLine.Substring("TERRASYS_BIND_ADDRESS=".Length).Trim() } else { "0.0.0.0" }
$probeHost = if ($bindAddress -in @("", "0.0.0.0", "::", "[::]")) { "127.0.0.1" } else { $bindAddress.TrimStart('[').TrimEnd(']') }
$uriHost = if ($probeHost.Contains(":")) { "[$probeHost]" } else { $probeHost }
if (-not $BaseUrl) { $BaseUrl = "http://${uriHost}:$httpPort" }

docker info *> $null
if ($LASTEXITCODE -ne 0) {
  throw "Docker is not running or unavailable. Run ./terrasys.sh start (Linux) or start-terrasys.cmd (Windows) first."
}

$containers = docker compose -f (Join-Path $root "services\docker-compose.yml") ps --format json | ConvertFrom-Json
$checks.Containers = @($containers).Count

$web = Invoke-WebRequest -UseBasicParsing -Uri "$baseUrl/healthz"
$checks.Web = $web.StatusCode

$api = Invoke-RestMethod -Uri "$baseUrl/api/health"
$checks.Api = $api.status
$checks.PostGIS = $api.postgis

$catalog = Invoke-RestMethod -Uri "$baseUrl/martin/catalog"
$checks.MartinSources = @($catalog.tiles.PSObject.Properties).Count

$packStatus = Invoke-RestMethod -Uri "$baseUrl/api/map-packs"
$allPacks = @($packStatus.packs)
if ($allPacks.Count -lt 500) { throw "Global map catalog is incomplete." }
$installedPacks = @($packStatus.packs | Where-Object { $_.installed })
if ($RecoveryInfo) { Assert-RecoveryPacks -Expected $RecoveryInfo.regionPacks -Actual $installedPacks }
if (@($installedPacks | Where-Object { -not $_.sizeMatches }).Count) { throw 'An installed map is incomplete.' }
foreach ($pack in $installedPacks) {
  $headers = curl.exe --max-time 20 -sS -I -H "Range: bytes=0-1023" "$baseUrl$($pack.url)"
  if ($LASTEXITCODE -ne 0 -or ($headers -join "`n") -notmatch "206 Partial Content") {
    throw "PMTiles range request failed for region pack $($pack.id)."
  }
}
$checks.PMTilesRange = "206"
$checks.RegionPacks = $installedPacks.Count
$checks.GlobalCatalogPacks = $allPacks.Count

$resources = Wait-TerraSysInventory -BaseUrl $baseUrl
if ($resources.summary.mapPackCount -ne $allPacks.Count -or @($resources.updateChecks).Count -lt 8) {
  throw "Resource inventory lifecycle checks are incomplete."
}
$checks.ResourceUpdateChecks = @($resources.updateChecks).Count

$weather = Invoke-RestMethod -Uri "$baseUrl/api/weather" -TimeoutSec 20
if (@($weather.features).Count -lt 1) { throw "Weather snapshot has no locations." }
$checks.WeatherLocations = @($weather.features).Count

$nautical = Invoke-RestMethod -Uri "$baseUrl/api/nautical" -TimeoutSec 30
$nauticalManifest = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $root 'products/nautical/nautical.manifest.json') | ConvertFrom-Json
if ($nautical.type -ne 'FeatureCollection' -or $nautical.features -isnot [array] -or
    $nautical.properties.status -eq 'not-installed' -or $null -eq $nauticalManifest.features -or
    @($nautical.features).Count -ne [int64]$nauticalManifest.features) { throw 'Nautical reference does not match its manifest.' }
$checks.NauticalFeatures = @($nautical.features).Count

$overview = Invoke-WebRequest -UseBasicParsing -Uri "$baseUrl/assets/overview/gray-earth.jpg" -TimeoutSec 20
if ($overview.StatusCode -ne 200 -or $overview.RawContentLength -lt 1MB) { throw "Global overview raster is unavailable." }
$checks.WorldOverview = $overview.StatusCode
# Request a real range without buffering the entire map if a proxy ignores it.
$discard = if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) { 'NUL' } else { '/dev/null' }
$overviewResult = curl.exe -fsS --max-time 20 --range 0-16383 -o $discard -w '%{http_code} %{size_download}' "$baseUrl/assets/overview/world-overview.pmtiles"
if ($LASTEXITCODE -ne 0 -or [string]$overviewResult -notmatch '^(200|206) (\d+)$' -or [long]$Matches[2] -lt 127) {
  throw "Global vector overview is unavailable."
}
$checks.WorldOverviewVector = [int]$Matches[1]

$capabilities = Invoke-RestMethod -Uri "$baseUrl/api/capabilities" -TimeoutSec 20
$checks.Geocoder = if (-not $capabilities.services.geocoder.available) { "not-ready" } elseif (-not $capabilities.services.geocoder.coverageComplete) { "ready-existing-scope" } elseif ($capabilities.services.geocoder.verified) { "ready" } else { "online-unverified" }
$checks.Routing = if (-not $capabilities.services.routing.available) { "not-ready" } elseif (-not $capabilities.services.routing.coverageComplete) { "ready-existing-scope" } elseif ($capabilities.services.routing.verified) { "ready" } else { "online-unverified" }
$checks.ElevationGrids = [int]$capabilities.services.elevation.files
$checks.Encyclopedia = if ($capabilities.services.encyclopedia.available) { "ready" } else { "not-ready" }
$advanced = if ($RecoveryInfo) { [bool]$RecoveryInfo.advancedCapabilities } else { [bool]$capabilities.source.product.sha256 }
if ($advanced) {
  foreach ($service in @("geocoder", "routing", "elevation", "encyclopedia")) {
    if (-not $capabilities.services.$service.available) {
      throw "Prepared advanced capability '$service' is not ready."
    }
  }
  $wiki = Invoke-WebRequest -UseBasicParsing -Uri "$baseUrl/wiki/catalog/v2/entries?count=-1" -TimeoutSec 20
  if ($wiki.Content -notmatch '<name>wikipedia_zh_all</name>' -or $wiki.Content -notmatch '<name>wikivoyage_zh_all</name>') {
    throw "Kiwix is missing the encyclopedia or travel-guide archive."
  }
  $checks.TravelGuide = "ready"
}

$latestBackup = Get-ChildItem (Join-Path $root "backups") -Directory -ErrorAction SilentlyContinue |
  Where-Object {
    (Test-Path -LiteralPath (Join-Path $_.FullName "manifest.json") -PathType Leaf) -and
    (Test-Path -LiteralPath (Join-Path $_.FullName "terrasys.dump") -PathType Leaf)
  } |
  Sort-Object Name -Descending | Select-Object -First 1
$checks.LatestBackup = if ($latestBackup) { $latestBackup.Name } else { "none" }

$checks | Format-Table -AutoSize
