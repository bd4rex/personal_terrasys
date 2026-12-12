param(
  [switch]$SkipEncyclopedia,
  [switch]$SkipTravelGuide,
  [switch]$SkipOverview,
  [switch]$SkipWeather,
  [switch]$SkipNautical,
  [switch]$SkipStart
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$source = Join-Path $root "raw\osm\china\terrasys-core-latest.osm.pbf"
$routingDirectory = Join-Path $root "products\routing\valhalla"
$routingSource = Join-Path $routingDirectory "terrasys-core-latest.osm.pbf"

$maintenance = Join-Path $root 'data/maintenance'
$alreadyActive = Test-Path -LiteralPath (Join-Path $maintenance 'shared-index-state.json') -PathType Leaf
if ($alreadyActive) {
  Write-Host 'Keeping the published shared source. Use rebuild-shared-indexes -ConfirmRebuild to change active coverage.'
}
else {
  & (Join-Path $PSScriptRoot "build-capability-source.ps1")
  New-Item -ItemType Directory -Force -Path $routingDirectory, (Join-Path $root "data\terrain-cache") | Out-Null
  if (-not (Test-Path -LiteralPath $routingSource -PathType Leaf) -or
      (Get-FileHash -LiteralPath $source).Hash -ne (Get-FileHash -LiteralPath $routingSource).Hash) {
    Write-Host "Copying the verified capability PBF into the Valhalla build directory..."
    Copy-Item -LiteralPath $source -Destination $routingSource -Force
  }
}

if (-not $SkipEncyclopedia) {
  & (Join-Path $PSScriptRoot "download-encyclopedia.ps1")
}
if (-not $SkipTravelGuide) {
  & (Join-Path $PSScriptRoot "download-travel-guide.ps1")
}
if (-not $SkipOverview) {
  & (Join-Path $PSScriptRoot "sync-overview-resources.ps1")
}
if (-not $SkipWeather) {
  & (Join-Path $PSScriptRoot "sync-weather.ps1")
}
if (-not $SkipNautical) {
  & (Join-Path $PSScriptRoot "build-nautical.ps1")
}
if (-not $alreadyActive) {
  . (Join-Path $PSScriptRoot 'shared-index-support.ps1')
  New-Item -ItemType Directory -Force -Path $maintenance | Out-Null
  # Defer validation until the first advanced start, also with -SkipStart.
  Write-TerraSysMapJournal (Join-Path $maintenance 'validate-shared-index.json') @{ volume=''; attempts=17280 }
}
if (-not $SkipStart) {
  & (Join-Path $PSScriptRoot "start-terrasys.ps1")
}
