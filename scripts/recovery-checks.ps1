function Assert-TerraSysRestoreComplete([string]$Root) {
  if (Test-Path -LiteralPath (Join-Path $Root 'data/restore-recovery/offline.json')) {
    throw 'Offline recovery is incomplete. Run restore-offline-kit.ps1 with the same kit, target and -Resume.'
  }
  if (Test-Path -LiteralPath (Join-Path $Root 'data/restore-recovery/active.json')) {
    throw 'A personal-data restore was interrupted. Run restore-terrasys.ps1 -RecoverInterrupted before starting TerraSys.'
  }
}

function Enter-TerraSysServiceStart {
  param([Parameter(Mandatory=$true)][string]$Root, [switch]$ForRestore)
  $directory = Join-Path $Root 'data/restore-recovery'
  New-Item -ItemType Directory -Force -Path $directory | Out-Null
  $lock = [IO.File]::Open((Join-Path $directory 'service.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
  try {
    if (-not $ForRestore) { Assert-TerraSysRestoreComplete $Root }
    return $lock
  }
  catch { $lock.Dispose(); throw }
}

function Assert-TerraSysRecoveryLease {
  param([string]$Root, [IO.FileStream]$Lease)
  if (-not $Lease.CanWrite -or $Lease.Name -ne [IO.Path]::GetFullPath((Join-Path $Root 'data/restore-recovery/service.lock')) -or
      -not (Test-Path -LiteralPath (Join-Path $Root 'data/restore-recovery/offline.json') -PathType Leaf)) {
    throw 'An active offline recovery transaction is required.'
  }
}

function Assert-TerraSysRestoredMedia {
  param([string]$Container, [string]$MediaRoot, [string[]]$ContextArgs = @())
  $sql = "SELECT json_build_object('files', COALESCE(json_agg(ref), '[]'::json)) FROM (SELECT DISTINCT stored_path, byte_size, sha256 FROM app.media) AS ref"
  $raw = docker @ContextArgs exec $Container psql -X -qAt -v ON_ERROR_STOP=1 -U gis -d terrasys -c $sql
  if ($LASTEXITCODE -ne 0) { throw 'Could not read restored media references.' }
  $references = ($raw -join [Environment]::NewLine) | ConvertFrom-Json
  if ($null -eq $references -or $references.files -isnot [array]) { throw 'Invalid restored media references.' }
  foreach ($ref in $references.files) {
    $relative = ([string]$ref.stored_path).Replace('\', '/')
    if (-not $relative -or [IO.Path]::IsPathRooted($relative) -or $relative.Contains(':') -or $relative.Split('/') -contains '..') {
      throw 'Invalid restored media path.'
    }
    $path = Join-Path $MediaRoot $relative
    if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or
        (Get-Item -LiteralPath $path).Length -ne [int64]$ref.byte_size -or
        (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $ref.sha256) {
      throw "Recovered photo does not match its database record: $relative"
    }
  }
  return $references.files.Count
}

function Assert-TerraSysRecoveryEnvironment {
  foreach ($name in @('POSTGIS_VOLUME_NAME','NOMINATIM_VOLUME_NAME','OSM_CARTO_VOLUME_NAME','VALHALLA_DATA_PATH',
      'COMPOSE_FILE','COMPOSE_ENV_FILES','COMPOSE_PROJECT_NAME','COMPOSE_PROFILES')) {
    if ([Environment]::GetEnvironmentVariable($name)) { throw "Remove the $name override before isolated recovery." }
  }
}

function Assert-TerraSysEmptyRecoveryEngine {
  # An empty target directory does not isolate Compose names on the same daemon.
  $names = @(docker ps -a --format '{{.Names}}')
  if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect existing recovery containers.' }
  $reserved = @($names | Where-Object { $_ -match '^terrasys-(postgis|martin|api|web|nominatim|valhalla|kiwix|osm-carto)$' })
  if ($reserved.Count) { throw "Existing TerraSys containers detected. Use an isolated recovery engine: $($reserved -join ', ')" }
  $volumes = @(docker volume ls --format '{{.Name}}')
  if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect recovery volumes.' }
  $pgVolume = if ($env:POSTGIS_VOLUME_NAME) { $env:POSTGIS_VOLUME_NAME } else { 'services_terrasys_postgis_data' }
  if ($volumes -contains $pgVolume) { throw "Refusing to reuse existing PostGIS volume: $pgVolume" }
  foreach ($name in @('services_terrasys_nominatim_data','terrasys_osm_carto_data')) {
    if ($volumes -contains $name) { throw "Refusing to reuse existing index volume: $name" }
  }
  Assert-TerraSysRecoveryEnvironment
}

function Assert-TerraSysRecoveryVolume {
  param([string]$Volume, [string]$RecoveryId)
  $raw = docker volume inspect $Volume
  if ($LASTEXITCODE -ne 0) { throw "Cannot inspect recovery volume $Volume." }
  $info = (($raw -join '') | ConvertFrom-Json)[0]
  if (-not $info.Labels -or $info.Labels.'terrasys.recovery' -ne $RecoveryId) {
    throw "Refusing to reuse a volume not owned by this recovery: $Volume"
  }
}

function Assert-TerraSysRecoveryCompose {
  # Resolve the effective configuration in the services directory. This covers
  # the environment, project defaults and the verified local image overrides.
  param([string]$Root, [object]$Recovery)
  Assert-TerraSysRecoveryEnvironment
  $existing = @(docker ps -a --format '{{.Names}}')
  if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect existing recovery containers.' }
  foreach ($name in $existing | Where-Object { $_ -match '^terrasys-(postgis|martin|api|web|nominatim|valhalla|kiwix|osm-carto)$' }) {
    $inspect = docker inspect $name
    if ($LASTEXITCODE -ne 0 -or (($inspect -join '') | ConvertFrom-Json)[0].Config.Labels.'terrasys.recovery' -ne $Recovery.id) {
      throw "Container does not belong to this recovery: $name"
    }
  }
  $raw = docker compose --profile advanced config --format json
  if ($LASTEXITCODE -ne 0 -or -not $raw) { throw 'Could not resolve the recovery Compose configuration.' }
  $config = ($raw -join [Environment]::NewLine) | ConvertFrom-Json
  $expected = @{
    postgis = @('terrasys_postgis_data','services_terrasys_postgis_data','/var/lib/postgresql/data')
    nominatim = @('terrasys_nominatim_data','services_terrasys_nominatim_data','/var/lib/postgresql/16/main')
    'osm-carto' = @('terrasys_osm_carto_data','terrasys_osm_carto_data','/data/database')
  }
  $volumes = @(docker volume ls --format '{{.Name}}')
  if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect recovery volumes.' }
  foreach ($service in $expected.Keys) {
    $key, $name, $destination = $expected[$service]
    $mounts = @($config.services.$service.volumes | Where-Object { $_.target.TrimEnd('/') -eq $destination })
    if ($mounts.Count -ne 1 -or $mounts[0].type -ne 'volume' -or $mounts[0].source -ne $key -or
        $config.volumes.$key.name -cne $name) { throw "Unexpected target volume for $service." }
    if ($name -in $volumes) { Assert-TerraSysRecoveryVolume $name $Recovery.id }
    elseif ($service -eq 'postgis' -and $Recovery.personalRestored) { throw 'Restored PostGIS volume is missing.' }
  }
  foreach ($entry in $config.services.PSObject.Properties) {
    $service = $entry.Name
    $key = switch ($service) { 'web' { 'nginx' } 'osm-carto' { 'osmCarto' } default { $service } }
    $id = [string]$Recovery.images.$key
    if ($id -notmatch '^sha256:[a-f0-9]{64}$' -or $entry.Value.image -ne "terrasys-recovery/${service}:$($id.Substring(7))" -or
        $entry.Value.pull_policy -ne 'never' -or $entry.Value.labels.'terrasys.recovery' -ne $Recovery.id) {
      throw "Unexpected offline recovery image or ownership for $service."
    }
  }
  $media = @($config.services.api.volumes | Where-Object { $_.target -eq '/data/media' })
  if ($media.Count -ne 1 -or $media[0].type -ne 'bind' -or
      [IO.Path]::GetFullPath($media[0].source) -cne [IO.Path]::GetFullPath((Join-Path $Root 'data/media'))) {
    throw 'Unexpected media bind mount in recovery configuration.'
  }
  $routing = @($config.services.valhalla.volumes | Where-Object { $_.target -eq '/custom_files' })
  if ($routing.Count -ne 1 -or $routing[0].type -ne 'bind' -or
      [IO.Path]::GetFullPath($routing[0].source) -cne [IO.Path]::GetFullPath((Join-Path $Root 'products/routing/valhalla'))) {
    throw 'Unexpected routing bind mount in recovery configuration.'
  }
}

function Restore-TerraSysIndexVolume {
  param([string]$Volume,[string]$Archive,[string]$Flag,[object]$Recovery,[string]$Journal,[string]$DockerDirectory)
  $existing = @(docker volume ls --format '{{.Name}}')
  if ($LASTEXITCODE -ne 0) { throw 'Could not list recovery volumes.' }
  if ($Volume -notin $existing) {
    if ($recovery.$Flag) { throw "Previously restored volume is missing: $Volume" }
    docker volume create --label "terrasys.recovery=$($recovery.id)" $Volume | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Creating recovery volume failed: $Volume" }
  }
  Assert-TerraSysRecoveryVolume $Volume $recovery.id
  if ($recovery.$Flag) { return }
  if ($Archive -notmatch '^docker/[a-zA-Z0-9_.-]+\.tar\.gz$') { throw "Unexpected index archive path: $Archive" }
  $mounted = @(docker ps -a --filter "volume=$Volume" --format '{{.Names}}')
  if ($LASTEXITCODE -ne 0 -or $mounted.Count) { throw "Recovery volume is in use: $Volume" }
  # Only a labelled, unmounted volume belonging to this transaction is
  # eligible for a replay of an interrupted extraction.
  $options = @('run','--pull=never','--network','none','--rm','-v',"$($Volume):/target",'-v',"$($dockerDirectory):/backup:ro")
  docker @options $recovery.images.postgis tar -C /target -xzf "/backup/$([IO.Path]::GetFileName($Archive))"
  if ($LASTEXITCODE -ne 0) { throw "Restoring index volume failed: $Volume" }
  $recovery.$Flag = $true
  Write-TerraSysMapJournal $journal $recovery
}

function Restore-TerraSysRecoveryIndexes {
  param([string]$Root,[string]$Kit,[object]$Recovery,[string]$Journal)
  $dockerDirectory = Join-Path $Kit 'docker'
  $kitInfo = Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $Kit 'kit-info.json') | ConvertFrom-Json
  if ($kitInfo.nominatimIndexIncluded) {
    Restore-TerraSysIndexVolume 'services_terrasys_nominatim_data' $kitInfo.nominatimIndexArchive 'nominatimRestored' $Recovery $Journal $dockerDirectory
  }
  if ($kitInfo.osmCartoIncluded) {
    $cartoVolume = 'terrasys_osm_carto_data'
    Restore-TerraSysIndexVolume $cartoVolume $kitInfo.osmCartoArchive 'cartoRestored' $Recovery $Journal $dockerDirectory
    $cartoManifest = Join-Path $Root 'products/osm-carto/osm-carto.manifest.json'
    $metadata = Get-Content -Encoding UTF8 -Raw -LiteralPath $cartoManifest | ConvertFrom-Json
    if ($metadata.storage) {
      $metadata.storage | Add-Member -NotePropertyName databaseVolume -NotePropertyValue $cartoVolume -Force
      Write-TerraSysMapJournal $cartoManifest $metadata
    }
  }
}

function Wait-TerraSysInventory {
  param([string]$BaseUrl, [int]$Attempts = 150, [int]$DelaySeconds = 2)
  for ($attempt = 0; $attempt -lt $Attempts; $attempt++) {
    try { $resources = Invoke-RestMethod -Uri "$BaseUrl/api/resources?cached=true" -TimeoutSec 10 }
    catch {
      if ($attempt -ne 0) { throw }
      $resources = Invoke-RestMethod -Uri "$BaseUrl/api/resources" -TimeoutSec 90
    }
    if ($resources.cache.state -ne 'building') { return $resources }
    if ($attempt + 1 -lt $Attempts) { Start-Sleep -Seconds $DelaySeconds }
  }
  throw 'Timed out waiting for initial resource inventory.'
}
