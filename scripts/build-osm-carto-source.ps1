param([switch]$Force, [IO.FileStream]$BuildLease)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot "catalog-utils.ps1")
$catalog = Get-TerraSysExpandedCatalog -Root $root
$packStatePath = Join-Path $root "data\maintenance\map-pack-state.json"
$disabledPackIds = @()
if (Test-Path -LiteralPath $packStatePath -PathType Leaf) {
  $packState = Get-Content -Encoding UTF8 -Raw -LiteralPath $packStatePath | ConvertFrom-Json
  $disabledPackIds = @($packState.disabledPackIds | ForEach-Object { [string]$_ })
}
$image = "terrasys-osmium:1"
$outputRoot = Join-Path $root "raw\osm\carto"
$staged = Join-Path $outputRoot "installed-regions.staged.osm.pbf"
$merged = Join-Path $outputRoot "installed-regions.merged.osm.pbf"
$manifestPath = Join-Path $outputRoot "installed-regions.manifest.json"

function Assert-NativeSuccess([string]$Operation) {
  if ($LASTEXITCODE -ne 0) { throw "$Operation failed with exit code $LASTEXITCODE." }
}

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw "Docker was not found on PATH." }
if (-not (docker image ls -q $image)) {
  docker build -t $image (Join-Path $root "services\tools\osmium")
  Assert-NativeSuccess "Building the Osmium image"
}

. (Join-Path $PSScriptRoot 'map-version-utils.ps1')
$ownedLock = $null
if ($BuildLease) {
  if (-not $BuildLease.CanWrite -or $BuildLease.Name -ne (Join-Path $root 'data/maintenance/osm-carto-build.lock')) {
    throw 'Invalid Carto build lease.'
  }
} else {
  $ownedLock = Enter-TerraSysCartoBuild $root
}
try {
$sourceLease = Enter-TerraSysMapSourceRead $root
try {
$inputs = @()
foreach ($dataset in @($catalog.datasets)) {
  $id = [string]$dataset.id
  if ($disabledPackIds -contains $id) { continue }
  $productPath = Join-Path $root "products\tiles\pmtiles\$id.pmtiles"
  $packManifestPath = Join-Path $root "products\tiles\pmtiles\$id.manifest.json"
  $productExists = Test-Path -LiteralPath $productPath -PathType Leaf
  $manifestExists = Test-Path -LiteralPath $packManifestPath -PathType Leaf
  if (-not $productExists -and -not $manifestExists) { continue }
  if ($productExists -ne $manifestExists) {
    throw "Regional pack $id is partially installed; both PMTiles and manifest are required."
  }

  $packManifest = Get-Content -Encoding UTF8 -Raw -LiteralPath $packManifestPath | ConvertFrom-Json
  $sourceRelative = ([string]$packManifest.source.file).Replace('/', '\')
  $sourcePath = Join-Path $root $sourceRelative
  if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) {
    throw "Regional source is missing for ${id}: $sourcePath"
  }
  $sourceInfo = Get-Item -LiteralPath $sourcePath
  $sourceHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $sourcePath).Hash.ToLowerInvariant()
  if ($sourceHash -ne ([string]$packManifest.source.sha256).ToLowerInvariant()) {
    throw "Regional source hash does not match the $id map manifest."
  }
  $inputs += [pscustomobject][ordered]@{
    id = $id
    file = $sourceRelative.Replace('\', '/')
    bytes = $sourceInfo.Length
    sha256 = $sourceHash
    sourceSequence = [string]$packManifest.source.sequenceNumber
    sourceUpdatedAt = [string]$packManifest.source.updatedAt
  }
}
if ($inputs.Count -lt 1) { throw "No enabled installed map packs are available for OSM Carto." }

New-Item -ItemType Directory -Force -Path $outputRoot | Out-Null
$inputSignature = ($inputs | ForEach-Object { "$($_.id):$($_.sha256)" }) -join ':'
$current = if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
  Get-Content -Encoding UTF8 -Raw -LiteralPath $manifestPath | ConvertFrom-Json
} else { $null }
if (-not $Force -and $current -and $current.inputSignature -eq $inputSignature -and
    $current.deduplication -eq "time-filter-latest" -and
    $current.product.file -cmatch '^raw/osm/carto/installed-regions(\.[0-9a-f]{64})?\.osm\.pbf$') {
  $cached = Join-Path $root $current.product.file
  if ((Test-Path -LiteralPath $cached -PathType Leaf) -and (Get-FileHash -LiteralPath $cached).Hash -eq $current.product.sha256) {
    Write-Host "OSM Carto source already matches $($inputs.Count) enabled installed map packs."
    Get-Item -LiteralPath $cached, $manifestPath | Select-Object FullName, Length, LastWriteTime
    return
  }
}

Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $merged -Force -ErrorAction SilentlyContinue
$containerInputs = @($inputs | ForEach-Object { "/data/$($_.file)" })
$snapshotTime = [DateTime]::UtcNow.AddYears(10).ToString("yyyy-MM-ddTHH:mm:ssZ")
try {
  $snapshotInput = $containerInputs[0]
  if ($containerInputs.Count -gt 1) {
    Write-Host "Merging $($inputs.Count) enabled installed regions for OSM Carto..."
    $snapshotInput = '/data/raw/osm/carto/installed-regions.merged.osm.pbf'
    docker run --rm -v "${root}:/data" $image merge @containerInputs -o $snapshotInput --overwrite
    Assert-NativeSuccess "Merging the OSM Carto source"
  }

  Write-Host "Deduplicating overlapping regional boundaries..."
  docker run --rm -v "${root}:/data" $image time-filter -F pbf `
    $snapshotInput $snapshotTime `
    -o /data/raw/osm/carto/installed-regions.staged.osm.pbf --overwrite
  Assert-NativeSuccess "Deduplicating the OSM Carto source"
  docker run --rm -v "${root}:/data" $image fileinfo -e /data/raw/osm/carto/installed-regions.staged.osm.pbf | Out-Host
  Assert-NativeSuccess "Validating the merged OSM Carto source"
  # The renderer manifest retains the previous immutable file until commit.
  # This source manifest is only a reusable input cache for the next build.
  $digest = (Get-FileHash -LiteralPath $staged).Hash.ToLowerInvariant()
  $relative = "raw/osm/carto/installed-regions.$digest.osm.pbf"
  $output = Join-Path $root $relative
  if (-not (Test-Path -LiteralPath $output -PathType Leaf) -or (Get-FileHash -LiteralPath $output).Hash -ne $digest) {
    Move-Item -LiteralPath $staged -Destination $output -Force
  }
}
finally {
  Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $merged -Force -ErrorAction SilentlyContinue
}

$outputInfo = Get-Item -LiteralPath $output
$manifest = [ordered]@{
  schemaVersion = 2
  generatedAt = (Get-Date).ToUniversalTime().ToString("o")
  scope = @($inputs.id)
  inputSignature = $inputSignature
  deduplication = "time-filter-latest"
  inputs = $inputs
  product = [ordered]@{
    file = $relative
    bytes = $outputInfo.Length
    sha256 = $digest
  }
}
Write-TerraSysMapJournal $manifestPath $manifest
}
finally { $sourceLease.Dispose() }
Get-Item -LiteralPath $output, $manifestPath | Select-Object FullName, Length, LastWriteTime
}
finally { if ($ownedLock) { $ownedLock.Dispose() } }
