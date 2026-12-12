# The Carto database, public tile cache and manifest form one installation.
# All changes below run with the service-start lease held by the caller.
. (Join-Path $PSScriptRoot 'map-version-utils.ps1')

function Set-TerraSysCartoSetting {
  param([string]$EnvFile, [ValidateSet('OSM_CARTO_IMAGE','OSM_CARTO_VOLUME_NAME')][string]$Name, [string]$Value)
  if ((-not $Value -and $Name -ne 'OSM_CARTO_VOLUME_NAME') -or $Value -match '[\r\n]') { throw 'Invalid Carto setting.' }
  $lines = @(Get-Content -Encoding UTF8 -LiteralPath $EnvFile | Where-Object { $_ -notmatch "^\s*$Name\s*=" })
  if ($Value) { $lines += "$Name=$Value" }
  $temp = "$EnvFile.$([guid]::NewGuid().ToString('N')).tmp"
  try {
    [IO.File]::Create($temp).Dispose()
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
      [IO.File]::SetUnixFileMode($temp, [IO.File]::GetUnixFileMode($EnvFile))
    }
    [IO.File]::WriteAllLines($temp, [string[]]$lines, [Text.UTF8Encoding]::new($false))
    [IO.File]::Replace($temp, $EnvFile, [NullString]::Value)
  }
  finally { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
}

function Invoke-TerraSysCartoCompose {
  param([string]$Root, [string[]]$Arguments)
  $files = @('-f', (Join-Path $Root 'services/docker-compose.yml'))
  $override = Join-Path $Root 'services/docker-compose.override.yml'
  if (Test-Path -LiteralPath $override -PathType Leaf) { $files += @('-f', $override) }
  docker compose @files --profile advanced @Arguments | Out-Host
  if ($LASTEXITCODE -ne 0) { throw "Carto service change failed with exit code $LASTEXITCODE." }
}

function Get-TerraSysCartoPaths {
  param([string]$Root, [string]$Id)
  if ($Id -cnotmatch '^[a-f0-9]{32}$') { throw 'Invalid Carto transaction identity.' }
  $data = [IO.Path]::GetFullPath((Join-Path $Root 'data'))
  return @{
    Journal = Join-Path $data 'maintenance/osm-carto-switch.json'
    Manifest = Join-Path $Root 'products/osm-carto/osm-carto.manifest.json'
    State = Join-Path $data 'maintenance/osm-carto-state.json'
    Env = Join-Path $Root 'services/.env'
    Cache = Join-Path $data 'osm-carto-tiles'
    Previous = Join-Path $data ".osm-carto-$Id.previous"
    Staged = Join-Path $data ".osm-carto-$Id.staged"
    Saved = Join-Path $data "maintenance/.osm-carto-$Id.manifest"
  }
}

function Remove-TerraSysCartoCache {
  # Only remove a disposable, transaction-specific directory under data/.
  param([string]$Root, [string]$Path)
  if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return }
  $data = [IO.Path]::GetFullPath((Join-Path $Root 'data'))
  $resolved = (Resolve-Path -LiteralPath $Path).Path
  if ([IO.Path]::GetDirectoryName($resolved) -cne $data -or
      [IO.Path]::GetFileName($resolved) -cnotmatch '^\.osm-carto-[0-9a-f]{32}\.(previous|staged)$' -or
      ((Get-Item -LiteralPath $resolved -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'Unsafe Carto cache cleanup path.'
  }
  Remove-Item -LiteralPath $resolved -Recurse -Force
}

function Remove-TerraSysUnusedCartoSources([string]$Root) {
  # Under the Carto build lock, keep the current and previous volume sources
  # and any reusable candidate. Only remove hash-named, generated local files.
  $directory = Join-Path $Root 'raw/osm/carto'
  if ((Test-Path -LiteralPath (Join-Path $Root 'data/maintenance/osm-carto-switch.json')) -or
      ((Get-Item -LiteralPath $directory).Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
  $state = Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $Root 'data/maintenance/osm-carto-state.json') | ConvertFrom-Json
  $active = Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $Root 'products/osm-carto/osm-carto.manifest.json') | ConvertFrom-Json
  $candidate = Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $directory 'installed-regions.manifest.json') | ConvertFrom-Json
  if (-not $state.source -or $state.source -ne $active.source.file -or -not $candidate.product.file) { return }
  $keep = @($state.source, $state.previousSource, $candidate.product.file)
  foreach ($file in Get-ChildItem -LiteralPath $directory -File -Filter 'installed-regions.*.osm.pbf') {
    if ($file.Name -cnotmatch '^installed-regions\.[0-9a-f]{64}\.osm\.pbf$' -or
        ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or "raw/osm/carto/$($file.Name)" -in $keep) { continue }
    Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
  }
}

function Repair-TerraSysCartoSwitch {
  param([string]$Root, [switch]$ReconcileServices)
  $journal = Join-Path $Root 'data/maintenance/osm-carto-switch.json'
  if (-not (Test-Path -LiteralPath $journal -PathType Leaf)) { return }
  $entry = Get-Content -Encoding UTF8 -LiteralPath $journal -Raw | ConvertFrom-Json
  if ($entry.schemaVersion -ne 1 -or $entry.previousVolume -notmatch '^[a-z0-9][a-z0-9_.-]*$' -or
      $entry.nextVolume -notmatch '^[a-z0-9][a-z0-9_.-]*$') { throw 'Invalid Carto switch journal. Preserve it for recovery.' }
  $paths = Get-TerraSysCartoPaths $Root $entry.id
  $state = if (Test-Path -LiteralPath $paths.State) { Get-Content -Encoding UTF8 -LiteralPath $paths.State -Raw | ConvertFrom-Json }
  $committed = $state -and $state.switchId -eq $entry.id
  if (-not $committed) {
    # A failed first install has no usable previous service to recreate. Only
    # detach the new renderer if it is actually attached to this candidate.
    if (-not $entry.previousReady -and $entry.nextVolume -cmatch '^terrasys_osm_carto_candidate_[0-9]{8}-[0-9]{6}-[a-f0-9]{8}$') {
      $attached = @(docker ps -aq --filter 'name=^/terrasys-osm-carto$' --filter "volume=$($entry.nextVolume)")
      if ($LASTEXITCODE -ne 0) { throw 'Could not verify candidate renderer. Carto journal retained.' }
      foreach ($id in $attached) {
        if ($id -notmatch '^[a-f0-9]{12,64}$') { throw 'Invalid Carto container identity.' }
        docker rm -f $id | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not detach the uncommitted renderer. Carto journal retained.' }
      }
    }
    $previous = if ($entry.restoreDefault) { '' } else { $entry.previousVolume }
    Set-TerraSysCartoSetting $paths.Env OSM_CARTO_VOLUME_NAME $previous
    # A moved original is the only evidence that replacement started. It
    # survives a second interruption, including between the two renames.
    if ([IO.Directory]::Exists($paths.Previous)) {
      if ([IO.Directory]::Exists($paths.Cache)) { [IO.Directory]::Move($paths.Cache, $paths.Staged) }
      [IO.Directory]::Move($paths.Previous, $paths.Cache)
    }
    if ($entry.hadManifest) { Set-TerraSysMapFile $paths.Saved $paths.Manifest $entry.id }
    elseif (Test-Path -LiteralPath $paths.Manifest) { Remove-Item -LiteralPath $paths.Manifest -Force }
    if ($ReconcileServices -and $entry.previousReady) {
      Invoke-TerraSysCartoCompose $Root @('up','-d','--force-recreate','--wait','--wait-timeout','900','osm-carto','api','web')
    }
  }
  Remove-Item -LiteralPath $journal -Force
  Remove-Item -LiteralPath $paths.Saved -Force -ErrorAction SilentlyContinue
  foreach ($disposable in @($paths.Staged, $paths.Previous)) {
    try { Remove-TerraSysCartoCache $Root $disposable }
    catch { Write-Warning "Unused Carto cache retained: $($_.Exception.Message)" }
  }
}
