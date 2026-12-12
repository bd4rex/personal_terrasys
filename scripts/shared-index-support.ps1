# Use the map journal's durable, same-directory replacement for JSON records.
. (Join-Path $PSScriptRoot 'map-version-utils.ps1')
. (Join-Path $PSScriptRoot 'index-probes.ps1')
. (Join-Path $PSScriptRoot 'index-candidate.ps1')

function Set-TerraSysIndexPointers {
  param([string]$EnvFile, [string]$Volume, [string]$Routing)
  if ($Volume -notmatch '^[A-Za-z0-9][A-Za-z0-9_.-]*$' -or -not $Routing -or $Routing -match '[\r\n]') {
    throw 'Invalid shared index pointers.'
  }
  $lines = @(Get-Content -Encoding UTF8 -LiteralPath $EnvFile | Where-Object {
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
  $switch = Get-Content -Encoding UTF8 -Raw -LiteralPath $journal | ConvertFrom-Json
  $statePath = Join-Path $Root 'data/maintenance/shared-index-state.json'
  $state = if (Test-Path -LiteralPath $statePath) { Get-Content -Encoding UTF8 -Raw -LiteralPath $statePath | ConvertFrom-Json }
  if ($switch.schemaVersion -ne 1 -or -not $switch.id) { throw 'Invalid shared index switch journal.' }
  # Publishing a verified state with this transaction ID is the commit point.
  $target = if ($state -and $state.switchId -eq $switch.id) { $switch.next } else { $switch.previous }
  if ($switch.pid -and $switch.pid -ne $PID -and (Get-Process -Id $switch.pid -ErrorAction SilentlyContinue)) {
    throw 'Shared index promotion may still be running. Wait for it to finish.'
  }
  $committed = $state -and $state.switchId -eq $switch.id
  if ($switch.candidateId) {
    Set-TerraSysPublishedCore -Root $Root -Record $switch -Rollback:(-not $committed)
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
  if ($switch.candidateId) { Remove-TerraSysCoreSnapshots $Root $switch -Committed:$committed }
}

function Register-TerraSysSharedIndexes {
  param(
    [string]$Root, [string]$Maintenance, [string]$Routing,
    [string]$Nominatim, [string]$Valhalla, [string]$Volume,
    [string[]]$ContextArgs = @(), [int]$Attempts = 120
  )
  $core = Join-Path $Root 'raw/osm/china'
  $manifest = Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $core 'terrasys-core.manifest.json') | ConvertFrom-Json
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
    $disabled = @((Get-Content -Encoding UTF8 -Raw -LiteralPath $preferences | ConvertFrom-Json).disabledPackIds)
  }
  $catalog = Get-TerraSysExpandedCatalog -Root $Root
  $inputs = @{}
  foreach ($entry in $manifest.inputs) { $inputs[[string]$entry.id] = [string]$entry.sha256 }
  $enabled = @()
  foreach ($dataset in $catalog.datasets) {
    $id = [string]$dataset.id
    $path = Join-Path $Root "products/tiles/pmtiles/$id.manifest.json"
    if ($id -in $disabled -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
    $pack = Get-Content -Encoding UTF8 -Raw -LiteralPath $path | ConvertFrom-Json
    if (-not $inputs[$id] -or $inputs[$id] -ne $pack.source.sha256 -or @($dataset.bounds).Count -ne 4) {
      throw "Shared index does not match enabled map: $id"
    }
    $enabled += [pscustomobject]@{id=$id;sha256=$inputs[$id]}
  }
  if (-not $enabled.Count) { throw 'No installed map available for shared index validation.' }
  $evidence = Join-Path $Root 'shared-index-snapshot.json'
  $saved = @()
  if (Test-Path -LiteralPath $evidence -PathType Leaf) {
    $snapshot = Get-Content -Raw -Encoding UTF8 -LiteralPath $evidence | ConvertFrom-Json
    if ($snapshot.sourceSha256 -ne $digest -or $snapshot.routingSha256 -ne
        (Get-FileHash -LiteralPath (Join-Path $Routing 'valhalla_tiles.tar')).Hash) { throw 'Restored indexes differ from snapshot.' }
    $saved = @($snapshot.probes | Where-Object { $_ })
  }
  # A drill may target a different engine. Use the archived probes rather
  # than falling back to tools on the default engine.
  $regions = @(Get-TerraSysIndexProbes $Root $enabled $saved -ContextArgs $ContextArgs)
  $ready = $false
  for ($attempt=0; $attempt -lt $Attempts; $attempt++) {
    docker @ContextArgs exec $Nominatim curl -fsS --max-time 5 http://127.0.0.1:8080/status *> $null
    $nomReady = $LASTEXITCODE -eq 0
    docker @ContextArgs exec $Valhalla curl -fsS --max-time 5 http://127.0.0.1:8002/status *> $null
    if ($nomReady -and $LASTEXITCODE -eq 0) { $ready = $true; break }
    Start-Sleep -Seconds 5
  }
  if (-not $ready) { throw 'Timed out waiting for shared indexes.' }
  # Native argument quoting in Windows PowerShell 5.1 loses embedded Go-template
  # string literals. Inspect JSON directly and require one matching mount.
  $nomInfo = docker @ContextArgs inspect $Nominatim
  if ($LASTEXITCODE -ne 0) { throw 'Could not inspect Nominatim.' }
  $nomMounts = @((($nomInfo -join '') | ConvertFrom-Json)[0].Mounts | Where-Object { $_.Destination -eq '/var/lib/postgresql/16/main' })
  if ($nomMounts.Count -ne 1 -or -not $nomMounts[0].Name -or ($Volume -and $Volume -ne $nomMounts[0].Name)) { throw 'Unexpected Nominatim volume.' }
  $mount = $nomMounts[0].Name
  $routingInfo = docker @ContextArgs inspect $Valhalla
  if ($LASTEXITCODE -ne 0) { throw 'Could not inspect Valhalla.' }
  $routeMounts = @((($routingInfo -join '') | ConvertFrom-Json)[0].Mounts | Where-Object { $_.Destination -eq '/custom_files' })
  if ($routeMounts.Count -ne 1 -or -not $routeMounts[0].Source) { throw 'Valhalla routing mount is missing.' }
  $mountedRouting = $routeMounts[0].Source
  if (-not (Test-TerraSysDockerHostPath $Routing $mountedRouting)) { throw 'Unexpected Valhalla routing mount.' }
  if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and $mountedRouting.StartsWith('/')) {
    # A guest-side bind also needs to expose the exact verified host source.
    $seen = docker @ContextArgs exec $Valhalla sha256sum /custom_files/terrasys-core-latest.osm.pbf
    if ($LASTEXITCODE -ne 0 -or -not $seen -or ($seen -split '\s+')[0] -ne $digest) {
      throw 'Valhalla routing mount exposes a different PBF.'
    }
  }
  docker @ContextArgs exec -u nominatim $Nominatim nominatim admin --check-database | Out-Host
  if ($LASTEXITCODE -ne 0) { throw 'Nominatim database validation failed.' }
  $points = @(Test-TerraSysRouteProbes $Valhalla $regions $ContextArgs)
  Assert-TerraSysReverseProbes $Nominatim $points $ContextArgs
  Write-TerraSysMapJournal (Join-Path $Maintenance 'shared-index-state.json') ([ordered]@{
    schemaVersion=1; strategy='blue-green'; status='active'; activatedAt=[DateTimeOffset]::Now.ToString('o')
    active=@{nominatimVolume=[string]$mount;valhallaPath=$Routing}
    sourceSha256=$digest; inputs=@($manifest.inputs); lastBuildMapAvailable=$true; probes=$points
  })
}
