function Assert-TerraSysRestoreComplete([string]$Root) {
  if (Test-Path -LiteralPath (Join-Path $Root 'data/restore-recovery/active.json')) {
    throw 'A personal-data restore was interrupted. Run restore-terrasys.ps1 -RecoverInterrupted before starting TerraSys.'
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
  foreach ($name in @('NOMINATIM_VOLUME_NAME','OSM_CARTO_VOLUME_NAME','VALHALLA_DATA_PATH','COMPOSE_FILE','COMPOSE_ENV_FILES')) {
    if ([Environment]::GetEnvironmentVariable($name)) { throw "Remove the $name override before isolated recovery." }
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
