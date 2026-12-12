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

function Get-TerraSysPersonalRestoreTarget {
  # Must run from this installation's services directory. Compose's default
  # project name is shared by every checkout. Check the actual bind mounts too.
  param([string]$Root, [object]$Expected)
  $raw = docker compose config --format json
  if ($LASTEXITCODE -ne 0 -or -not $raw) { throw 'Cannot resolve the personal restore project.' }
  $config = ($raw -join '') | ConvertFrom-Json
  $servicesPath = Join-Path $Root 'services'
  $mediaPath = Join-Path $Root 'data/media'
  $media = @($config.services.api.volumes | Where-Object { $_.target -eq '/data/media' })
  $db = @($config.services.postgis.volumes | Where-Object { $_.target -eq '/var/lib/postgresql/data' })
  $volume = [string]$config.volumes.terrasys_postgis_data.name
  if (-not $config.name -or $config.services.postgis.container_name -cne 'terrasys-postgis' -or
      $db.Count -ne 1 -or $db[0].type -ne 'volume' -or $db[0].source -cne 'terrasys_postgis_data' -or -not $volume -or
      $media.Count -ne 1 -or $media[0].type -ne 'bind' -or -not (Test-TerraSysDockerHostPath $mediaPath $media[0].source)) {
    throw 'Unexpected database or media configuration for personal restore.'
  }
  $raw = docker inspect terrasys-postgis
  if ($LASTEXITCODE -ne 0 -or -not $raw) { throw 'Cannot inspect PostGIS. Start this installation before restoring.' }
  $container = (($raw -join '') | ConvertFrom-Json)[0]
  $labels = $container.Config.Labels
  $mounted = @($container.Mounts | Where-Object { $_.Destination -eq '/var/lib/postgresql/data' })
  if ([string]$container.Id -cnotmatch '^[a-f0-9]{64}$' -or $mounted.Count -ne 1 -or $mounted[0].Name -cne $volume -or
      $labels.'com.docker.compose.service' -cne 'postgis' -or $labels.'com.docker.compose.project' -cne $config.name -or
      -not (Test-TerraSysDockerHostPath $servicesPath $labels.'com.docker.compose.project.working_dir')) {
    throw 'PostGIS does not belong to this installation or its configured volume.'
  }
  $target = [ordered]@{project=$config.name; directory=$servicesPath; media=$mediaPath; volume=$volume; container=$container.Id}
  if ($Expected) {
    foreach ($field in $target.Keys) {
      if ($Expected.$field -cne $target[$field]) { throw "Personal restore target changed: $field. Checkpoint retained." }
    }
  }
  $existing = @(docker ps -a --filter 'name=^/terrasys-api$' --format '{{.Names}}')
  if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect API ownership for personal restore.' }
  if ('terrasys-api' -in $existing) {
    $raw = docker inspect terrasys-api
    if ($LASTEXITCODE -ne 0 -or -not $raw) { throw 'Cannot inspect API media mount.' }
    $api = (($raw -join '') | ConvertFrom-Json)[0]
    $actual = @($api.Mounts | Where-Object { $_.Destination -eq '/data/media' })
    if ($actual.Count -ne 1 -or $actual[0].Type -ne 'bind' -or
        -not (Test-TerraSysDockerHostPath $mediaPath $actual[0].Source) -or
        $api.Config.Labels.'com.docker.compose.project' -cne $config.name -or
        -not (Test-TerraSysDockerHostPath $servicesPath $api.Config.Labels.'com.docker.compose.project.working_dir')) {
      throw 'API media mount does not belong to this installation.'
    }
  }
  return [pscustomobject]$target
}

function Assert-TerraSysRecoveryEnvironment {
  foreach ($name in @('POSTGIS_VOLUME_NAME','NOMINATIM_VOLUME_NAME','OSM_CARTO_VOLUME_NAME','VALHALLA_DATA_PATH',
      'COMPOSE_FILE','COMPOSE_ENV_FILES','COMPOSE_PROJECT_NAME','COMPOSE_PROFILES','COMPOSE_DISABLE_ENV_FILE',
      'POSTGRES_PASSWORD','NOMINATIM_PASSWORD','VALHALLA_FORCE_REBUILD','VALHALLA_IGNORE_PBF',
      'TERRASYS_HTTP_PORT','TERRASYS_BIND_ADDRESS','TERRASYS_API_UID','TERRASYS_API_GID','OSM_CARTO_IMAGE','NOMINATIM_IMAGE')) {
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
  param([string]$Root, [object]$Recovery, [string]$Password, [string]$NominatimPassword)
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
      -not (Test-TerraSysDockerHostPath (Join-Path $Root 'data/media') $media[0].source)) {
    throw 'Unexpected media bind mount in recovery configuration.'
  }
  $routing = @($config.services.valhalla.volumes | Where-Object { $_.target -eq '/custom_files' })
  if ($routing.Count -ne 1 -or $routing[0].type -ne 'bind' -or
      -not (Test-TerraSysDockerHostPath (Join-Path $Root 'products/routing/valhalla') $routing[0].source)) {
    throw 'Unexpected routing bind mount in recovery configuration.'
  }
  $connection = "postgres://gis:${Password}@postgis:5432/terrasys"
  if (-not $Password -or $config.services.postgis.environment.POSTGRES_PASSWORD -cne $Password -or
      $config.services.api.environment.DATABASE_URL -cne $connection -or
      $config.services.martin.environment.DATABASE_URL -cne $connection -or
      -not $NominatimPassword -or $config.services.nominatim.environment.NOMINATIM_PASSWORD -cne $NominatimPassword -or
      [string]$config.services.valhalla.environment.force_rebuild -ne 'False' -or
      [string]$config.services.valhalla.environment.use_tiles_ignore_pbf -ne 'True') {
    throw 'Unexpected database credentials or routing rebuild settings in recovery configuration.'
  }
  $ports = @($config.services.web.ports | Where-Object { $_.target -eq 80 -and $_.protocol -eq 'tcp' })
  if ($ports.Count -ne 1 -or [string]$ports[0].published -notmatch '^\d{1,5}$' -or
      [int]$ports[0].published -lt 1 -or [int]$ports[0].published -gt 65535) { throw 'Unexpected Web port in recovery configuration.' }
  $address = [string]$ports[0].host_ip
  if ($address -in @('', '0.0.0.0')) { $address = '127.0.0.1' }
  if ($address -eq '::') { $address = '::1' }
  $ip = $null
  if (-not [Net.IPAddress]::TryParse($address, [ref]$ip)) { throw 'Invalid recovery Web bind address.' }
  return ([UriBuilder]::new('http', $ip.ToString(), [int]$ports[0].published)).Uri.GetLeftPart([UriPartial]::Authority)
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
