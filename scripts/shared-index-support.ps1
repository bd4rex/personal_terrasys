# Use the map journal's durable, same-directory replacement for JSON records.
. (Join-Path $PSScriptRoot 'map-version-utils.ps1')

function Set-TerraSysIndexPointers {
  param([string]$EnvFile, [string]$Volume, [string]$Routing)
  if ($Volume -notmatch '^[A-Za-z0-9][A-Za-z0-9_.-]*$' -or -not $Routing -or $Routing -match '[\r\n]') {
    throw 'Invalid shared index pointers.'
  }
  $lines = @(Get-Content -LiteralPath $EnvFile | Where-Object {
    $_ -notmatch '^\s*(NOMINATIM_VOLUME_NAME|VALHALLA_DATA_PATH)\s*='
  })
  $lines += "NOMINATIM_VOLUME_NAME=$Volume"
  $lines += "VALHALLA_DATA_PATH=$($Routing.Replace('\', '/'))"
  $temporary = "$EnvFile.$([guid]::NewGuid().ToString('N')).tmp"
  try {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
      [IO.File]::Create($temporary).Dispose()
      [IO.File]::SetUnixFileMode($temporary, [IO.File]::GetUnixFileMode($EnvFile))
    }
    [IO.File]::WriteAllLines($temporary, [string[]]$lines, [Text.UTF8Encoding]::new($false))
    [IO.File]::Replace($temporary, $EnvFile, [NullString]::Value)
  }
  finally { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue }
}

function Repair-TerraSysIndexSwitch {
  param([string]$Root, [switch]$ReconcileServices)
  $journal = Join-Path $Root 'data/maintenance/shared-index-switch.json'
  if (-not (Test-Path -LiteralPath $journal -PathType Leaf)) { return }
  $switch = Get-Content -Raw -LiteralPath $journal | ConvertFrom-Json
  $statePath = Join-Path $Root 'data/maintenance/shared-index-state.json'
  $state = if (Test-Path -LiteralPath $statePath) { Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json }
  if ($switch.schemaVersion -ne 1 -or -not $switch.id) { throw 'Invalid shared index switch journal.' }
  # Publishing a verified state with this transaction ID is the commit point.
  $target = if ($state -and $state.switchId -eq $switch.id) { $switch.next } else { $switch.previous }
  if ($switch.pid -and $switch.pid -ne $PID -and (Get-Process -Id $switch.pid -ErrorAction SilentlyContinue)) {
    throw 'Shared index promotion may still be running. Wait for it to finish.'
  }
  $services = Join-Path $Root 'services'
  Set-TerraSysIndexPointers (Join-Path $services '.env') $target.nominatimVolume $target.valhallaPath
  if ($ReconcileServices) {
    Push-Location $services
    try {
      docker compose --profile advanced up -d --force-recreate --wait --wait-timeout 1200 nominatim valhalla api web | Out-Host
      if ($LASTEXITCODE -ne 0) { throw 'Could not reconcile interrupted shared index switch. Journal retained.' }
    }
    finally { Pop-Location }
  }
  Remove-Item -LiteralPath $journal -Force
}

function Register-TerraSysSharedIndexes {
  param(
    [string]$Root, [string]$Maintenance, [string]$Routing,
    [string]$Nominatim, [string]$Valhalla, [string]$Volume,
    [string[]]$ContextArgs = @(), [int]$Attempts = 120
  )
  $core = Join-Path $Root 'raw/osm/china'
  $manifest = Get-Content -Raw -LiteralPath (Join-Path $core 'terrasys-core.manifest.json') | ConvertFrom-Json
  $digest = [string]$manifest.product.sha256
  if ($digest -notmatch '^[a-f0-9]{64}$' -or -not $manifest.inputs) { throw 'Incomplete shared index source manifest.' }
  foreach ($directory in @($core, $Routing)) {
    if ((Get-FileHash -LiteralPath (Join-Path $directory 'terrasys-core-latest.osm.pbf')).Hash -ne $digest) {
      throw 'Shared index source and routing PBF do not match.'
    }
  }
  $disabled = @()
  $preferences = Join-Path $Maintenance 'map-pack-state.json'
  if (Test-Path -LiteralPath $preferences) {
    $disabled = @((Get-Content -Raw -LiteralPath $preferences | ConvertFrom-Json).disabledPackIds)
  }
  $catalog = Get-TerraSysExpandedCatalog -Root $Root
  $inputs = @{}
  foreach ($entry in $manifest.inputs) { $inputs[[string]$entry.id] = [string]$entry.sha256 }
  $points = @()
  foreach ($dataset in $catalog.datasets) {
    $id = [string]$dataset.id
    $path = Join-Path $Root "products/tiles/pmtiles/$id.manifest.json"
    if ($id -in $disabled -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
    $pack = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
    if (-not $inputs[$id] -or $inputs[$id] -ne $pack.source.sha256 -or @($dataset.bounds).Count -ne 4) {
      throw "Shared index does not match enabled map: $id"
    }
    $b = $dataset.bounds
    $points += [pscustomobject]@{ id=$id; lat=([double]$b[1]+$b[3])/2; lon=([double]$b[0]+$b[2])/2 }
  }
  if (-not $points.Count) { throw 'No installed map available for shared index validation.' }
  $ready = $false
  for ($attempt=0; $attempt -lt $Attempts; $attempt++) {
    docker @ContextArgs exec $Nominatim curl -fsS --max-time 5 http://127.0.0.1:8080/status *> $null
    $nomReady = $LASTEXITCODE -eq 0
    docker @ContextArgs exec $Valhalla curl -fsS --max-time 5 http://127.0.0.1:8002/status *> $null
    if ($nomReady -and $LASTEXITCODE -eq 0) { $ready = $true; break }
    Start-Sleep -Seconds 5
  }
  if (-not $ready) { throw 'Timed out waiting for shared indexes.' }
  $mount = docker @ContextArgs inspect --format '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql/16/main"}}{{.Name}}{{end}}{{end}}' $Nominatim
  if ($LASTEXITCODE -ne 0 -or -not $mount -or ($Volume -and $Volume -ne $mount)) { throw 'Unexpected Nominatim volume.' }
  $mountedRouting = docker @ContextArgs inspect --format '{{range .Mounts}}{{if eq .Destination "/custom_files"}}{{.Source}}{{end}}{{end}}' $Valhalla
  if ($LASTEXITCODE -ne 0 -or -not $mountedRouting) { throw 'Valhalla routing mount is missing.' }
  if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -and
      [IO.Path]::GetFullPath($Routing) -cne [IO.Path]::GetFullPath([string]$mountedRouting)) { throw 'Unexpected Valhalla routing mount.' }
  docker @ContextArgs exec -u nominatim $Nominatim nominatim admin --check-database | Out-Host
  if ($LASTEXITCODE -ne 0) { throw 'Nominatim database validation failed.' }
  foreach ($point in $points) {
    $json = @{locations=@(@{lat=$point.lat;lon=$point.lon},@{lat=$point.lat+0.02;lon=$point.lon+0.03});costing='auto'} | ConvertTo-Json -Compress -Depth 5
    $route = docker @ContextArgs exec $Valhalla curl -fsS --max-time 30 "http://127.0.0.1:8002/route?json=$([uri]::EscapeDataString($json))"
    if ($LASTEXITCODE -ne 0 -or -not (($route -join '') | ConvertFrom-Json).trip.legs) { throw "Route probe failed for $($point.id)" }
    $reverse = docker @ContextArgs exec $Nominatim curl -fsS --max-time 20 "http://127.0.0.1:8080/reverse?lat=$($point.lat)&lon=$($point.lon)&format=jsonv2"
    if ($LASTEXITCODE -ne 0 -or -not (($reverse -join '') | ConvertFrom-Json).display_name) { throw "Geocoder probe failed for $($point.id)" }
  }
  Write-TerraSysMapJournal (Join-Path $Maintenance 'shared-index-state.json') ([ordered]@{
    schemaVersion=1; strategy='blue-green'; status='active'; activatedAt=[DateTimeOffset]::Now.ToString('o')
    active=@{nominatimVolume=[string]$mount;valhallaPath=$Routing}
    sourceSha256=$digest; inputs=@($manifest.inputs); lastBuildMapAvailable=$true
  })
}
