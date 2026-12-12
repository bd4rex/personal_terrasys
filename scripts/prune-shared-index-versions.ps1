param(
  [ValidateSet(0, 1)][int]$KeepPrevious = 1,
  [switch]$ConfirmPrune,
  [IO.FileStream]$BuildLease
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'map-version-utils.ps1')
. (Join-Path $PSScriptRoot 'recovery-checks.ps1')
$statePath = Join-Path $root "data\maintenance\shared-index-state.json"
$buildPath = Join-Path $root 'data/maintenance/shared-index-build.lock'
$ownedLock = $null
$serviceLease = $null
try {
if ($BuildLease) {
  if (-not $BuildLease.CanWrite -or $BuildLease.Name -cne $buildPath) { throw 'Invalid shared index build lease.' }
} else {
  $ownedLock = [IO.File]::Open($buildPath, 'OpenOrCreate', 'ReadWrite', 'None')
}
$serviceLease = Enter-TerraSysServiceStart -Root $root
if (Test-Path -LiteralPath (Join-Path $root 'data/maintenance/shared-index-switch.json')) {
  throw 'Complete shared index recovery before pruning versions.'
}
$routingRoot = [IO.Path]::GetFullPath((Join-Path $root "products\routing"))
$versionsRoot = Join-Path $routingRoot "versions"
foreach ($directory in @((Join-Path $root 'products'), $routingRoot, $versionsRoot)) {
  if ((Test-Path -LiteralPath $directory) -and ((Get-Item -LiteralPath $directory -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw "Cannot prune through a linked routing parent: $directory"
  }
}

function Assert-NativeSuccess([string]$Operation) {
  if ($LASTEXITCODE -ne 0) { throw "$Operation failed with exit code $LASTEXITCODE." }
}

function Get-ActiveMount([string]$Container, [string]$Destination, [string]$Property) {
  $inspect = (docker inspect $Container | ConvertFrom-Json)[0]
  Assert-NativeSuccess "Inspecting $Container"
  $mounts = @($inspect.Mounts | Where-Object { $_.Destination -eq $Destination })
  if ($mounts.Count -ne 1 -or -not $mounts[0].$Property) { throw "$Container does not mount $Destination." }
  return [string]$mounts[0].$Property
}

function Assert-ActiveRouting {
  if ($env:NOMINATIM_VOLUME_NAME -or $env:VALHALLA_DATA_PATH) { throw 'Cannot prune with active process overrides.' }
  $values = @{}
  foreach ($line in Get-Content -LiteralPath (Join-Path $root 'services/.env') -Encoding UTF8) {
    if ($line -match '^\s*(NOMINATIM_VOLUME_NAME|VALHALLA_DATA_PATH)\s*=(.*)$') {
      $values[$Matches[1]] = $Matches[2].Trim().Trim('"', "'")
    }
  }
  $configuredVolume = if ($values.NOMINATIM_VOLUME_NAME) { $values.NOMINATIM_VOLUME_NAME } else { 'services_terrasys_nominatim_data' }
  $configuredRouting = if ($values.VALHALLA_DATA_PATH) { $values.VALHALLA_DATA_PATH } else { '../products/routing/valhalla' }
  if (-not [IO.Path]::IsPathRooted($configuredRouting)) { $configuredRouting = Join-Path (Join-Path $root 'services') $configuredRouting }
  $volume = Get-ActiveMount 'terrasys-nominatim' '/var/lib/postgresql/16/main' 'Name'
  $routing = Get-ActiveMount 'terrasys-valhalla' '/custom_files' 'Source'
  if ($volume -cne $activeVolume -or $volume -cne $configuredVolume -or
      -not (Test-TerraSysDockerHostPath $activeRouting $routing) -or
      -not (Test-TerraSysDockerHostPath $configuredRouting $routing) -or
      (Get-FileHash -LiteralPath $statePath).Hash -ne $stateHash) {
    throw 'Shared index state, configuration and active mounts disagree. Nothing can be pruned safely.'
  }
}

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw "Docker is required." }
docker info *> $null
Assert-NativeSuccess "Checking Docker"

$stateHash = (Get-FileHash -LiteralPath $statePath).Hash
$state = Get-Content -Encoding UTF8 -Raw -LiteralPath $statePath | ConvertFrom-Json
if ($state.status -ne 'active' -or -not $state.active.nominatimVolume -or -not $state.active.valhallaPath) {
  throw 'Cannot prune without a verified active shared index.'
}
$activeVolume = [string]$state.active.nominatimVolume
$activeRouting = Resolve-TerraSysDockerHostPath $state.active.valhallaPath
Assert-ActiveRouting
$pbf = Join-Path $activeRouting 'terrasys-core-latest.osm.pbf'
if (-not (Test-Path -LiteralPath (Join-Path $activeRouting 'valhalla_tiles.tar') -PathType Leaf) -or
    -not $state.sourceSha256 -or (Get-FileHash -LiteralPath $pbf).Hash -ne $state.sourceSha256) {
  throw 'Cannot prune while the active routing archive or its source is missing or changed.'
}
$previousVolume = if ($state -and $state.previous) { [string]$state.previous.nominatimVolume } else { "" }
$previousRouting = if ($state.previous.valhallaPath) { Resolve-TerraSysDockerHostPath $state.previous.valhallaPath } else { "" }

$keepVolumes = @($activeVolume)
$keepRouting = @($activeRouting)
if ($KeepPrevious -eq 1) {
  if ($previousVolume) { $keepVolumes += $previousVolume }
  if ($previousRouting) { $keepRouting += $previousRouting }
}

$volumeCandidates = @(docker volume ls --filter "label=terrasys.role=shared-index-candidate" --format '{{.Name}}')
Assert-NativeSuccess "Inspecting candidate volumes"
if ($KeepPrevious -eq 0 -and $previousVolume) { $volumeCandidates += $previousVolume }
$removeVolumes = @($volumeCandidates | Where-Object { $_ -and $keepVolumes -notcontains $_ } | Sort-Object -Unique)

$routingCandidates = @()
if (Test-Path -LiteralPath $versionsRoot -PathType Container) {
  $routingCandidates += @(Get-ChildItem -LiteralPath $versionsRoot -Directory -Force |
    Where-Object { $_.Name -match '^\d{8}-\d{6}$' } | ForEach-Object { $_.FullName })
}
if ($KeepPrevious -eq 0 -and $previousRouting) { $routingCandidates += $previousRouting }
$removeRouting = @($routingCandidates | Where-Object { $_ -and $keepRouting -notcontains $_ } | Sort-Object -Unique)

[pscustomobject]@{
  ActiveNominatim = $activeVolume
  ActiveValhalla = $activeRouting
  PreviousRetention = $KeepPrevious
  VolumesToRemove = @($removeVolumes)
  RoutingPathsToRemove = @($removeRouting)
} | Format-List

if (-not $ConfirmPrune) {
  Write-Host "Plan only. Re-run with -ConfirmPrune to remove the listed obsolete shared-index versions."
  return
}

Assert-ActiveRouting
foreach ($volume in $removeVolumes) {
  $mountedBy = @(docker ps -a --filter "volume=$volume" --format '{{.Names}}')
  Assert-NativeSuccess "Checking volume $volume"
  if ($mountedBy.Count -gt 0) { throw "Refusing to remove mounted volume $volume ($($mountedBy -join ', '))." }
  docker volume rm $volume | Out-Null
  Assert-NativeSuccess "Removing obsolete Nominatim volume $volume"
}

foreach ($path in $removeRouting) {
  $resolved = Resolve-TerraSysDockerHostPath $path
  $managed = ([IO.Path]::GetDirectoryName($resolved) -ceq $versionsRoot -and [IO.Path]::GetFileName($resolved) -match '^\d{8}-\d{6}$') -or
    $resolved -ceq (Join-Path $routingRoot 'valhalla')
  $prefix = $resolved + [IO.Path]::DirectorySeparatorChar
  $containsKept = @($keepRouting | Where-Object { $_.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
  if (-not $managed -or $resolved -in $keepRouting -or $containsKept.Count) {
    throw "Refusing to remove unsafe or active routing path: $resolved"
  }
  if (Test-Path -LiteralPath $resolved -PathType Container) {
    if ((Get-Item -LiteralPath $resolved -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Refusing to prune a linked routing directory.' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
  }
}

if ($KeepPrevious -eq 0 -and $state -and $state.previous) {
  $state.previous = $null
  Write-TerraSysMapJournal $statePath $state
}

Write-Host "Shared-index retention complete."
}
finally {
  if ($serviceLease) { $serviceLease.Dispose() }
  if ($ownedLock) { $ownedLock.Dispose() }
}
