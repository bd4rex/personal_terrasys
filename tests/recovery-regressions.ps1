# Only disposable files and mocked Docker/HTTP responses. No engine is contacted.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'scripts/recovery-checks.ps1')
. (Join-Path $repo 'scripts/shared-index-support.ps1')
. (Join-Path $repo 'scripts/offline-kit-support.ps1')
$root = Join-Path ([IO.Path]::GetTempPath()) ('terrasys-recovery-checks-' + [guid]::NewGuid().ToString('N'))
function Assert-Recovery([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Expect-Rejection([scriptblock]$Action, [string]$Pattern) {
  try { & $Action | Out-Null } catch { if ($_.Exception.Message -match $Pattern) { return }; throw }
  throw "Expected rejection: $Pattern"
}
$mode = ''
$observed = [Collections.Generic.List[string]]::new()
$script:running = $true
function docker {
  $global:LASTEXITCODE = 0
  $observed.Add($args -join ' ')
  switch ($args[0]) {
    'ps' { if ($mode -eq 'collision') { return 'terrasys-api' }; return }
    'volume' {
      if ($args[1] -eq 'ls' -and $mode -eq 'old-data') { return 'services_terrasys_postgis_data' }
      if ($args[1] -eq 'ls' -and $mode -eq 'cleanup') { return 'nom-new' }
      return
    }
    'inspect' {
      if ($args[-1] -eq 'nom') { return '[{"Mounts":[{"Destination":"/var/lib/postgresql/16/main","Name":"new-volume"}]}]' }
      if ($args[-1] -eq 'route') { return (@{Mounts=@(@{Destination='/custom_files';Source=$routeMount})} | ConvertTo-Json -Depth 5) }
      if ($script:running) { return '{"Status":"running","Running":true,"Health":{"Status":"healthy"}}' }
      return '{"Status":"exited","Running":false,"ExitCode":0,"FinishedAt":"stable"}'
    }
    'exec' {
      if ($args -contains 'sha256sum') { if ($mode -eq 'wrong-digest') {return 'bad'}; return "$digest  /custom_files/terrasys-core-latest.osm.pbf" }
      if ($args[-1] -match '/reverse') { return '{"display_name":"local"}' }
      if ($args[-1] -match '/route') {
        if ($mode -eq 'broken-route') { return '{}' }
        return '{"trip":{"legs":[{}]}}'
      }
      return
    }
    'stop' {
      if ($mode -eq 'fail-stop') { $global:LASTEXITCODE = 1; return }
      if ($mode -ne 'still-running') { $script:running = $false }
      return
    }
    'start' {
      if ($mode -eq 'fail-start') { $global:LASTEXITCODE = 1; return }
      $script:running = $true
      return
    }
    'run' { return }
    default { throw "Unexpected Docker operation: $args" }
  }
}
try {
  $maintenanceRoot = Join-Path $root 'data/maintenance'
  $jobsRoot = Join-Path $maintenanceRoot 'jobs'
  $logsRoot = Join-Path $maintenanceRoot 'logs'
  $inventoryRevisionPath = Join-Path $maintenanceRoot 'resource-inventory-revision.json'
  $utf8 = [Text.UTF8Encoding]::new($false)
  $routingDirectory = Join-Path $root 'products/routing/valhalla'
  $products = Join-Path $root 'products/tiles/pmtiles'
  $services = Join-Path $root 'services'
  $core = Join-Path $root 'raw/osm/china'
  New-Item -ItemType Directory -Force -Path $jobsRoot,$logsRoot,$services,$products,$routingDirectory,$core | Out-Null

  $mode = 'old-data'
  Expect-Rejection { Assert-TerraSysEmptyRecoveryEngine } 'PostGIS volume'
  $mode = 'collision'
  Expect-Rejection { Assert-TerraSysEmptyRecoveryEngine } 'existing TerraSys containers'
  Assert-Recovery (-not ($observed -match 'compose|start|exec')) 'Recovery touched an existing database'
  foreach ($mode in @('fail-stop','still-running','fail-start','normal','already-stopped')) {
    $observed.Clear()
    $script:running = $mode -ne 'already-stopped'
    $export = { Export-TerraSysDatabaseVolume database volume $root archive }
    if ($mode -in @('fail-stop','still-running')) {
      Expect-Rejection $export 'stop'
      Assert-Recovery (-not ($observed -match '^run ')) 'Archived a running database'
    } elseif ($mode -eq 'fail-start') { Expect-Rejection $export 'restart' }
    else {
      & $export
      Assert-Recovery ([bool]($observed -match '^run ')) 'Missing archive'
      Assert-Recovery ($script:running -eq ($mode -eq 'normal')) 'Snapshot changed initial service state'
    }
  }
  $script:requests = 0
  function Invoke-RestMethod {
    param($Uri,$TimeoutSec)
    $script:requests++
    if ($script:requests -lt 3) { return @{ cache = @{ state = 'building' } } }
    return @{ cache = @{ state = 'cached' } }
  }
  Expect-Rejection { Wait-TerraSysInventory 'http://fixture' 2 0 } 'Timed out'
  $script:requests = 0
  $ready = Wait-TerraSysInventory 'http://fixture' 3 0
  Assert-Recovery ($ready.cache.state -eq 'cached' -and $script:requests -eq 3) 'Cold start did not wait for inventory'
  $scripts = Join-Path $root 'scripts'
  New-Item -ItemType Directory -Force -Path $scripts,(Join-Path $root 'data/restore-recovery') | Out-Null
  foreach ($name in @('start-web.ps1','recovery-checks.ps1')) {
    Copy-Item -LiteralPath (Join-Path $repo "scripts/$name") -Destination $scripts
  }
  Write-TerraSysMapJournal (Join-Path $root 'data/restore-recovery/active.json') @{}
  $observed.Clear()
  Expect-Rejection { & (Join-Path $scripts 'start-web.ps1') } 'RecoverInterrupted'
  Assert-Recovery ($observed.Count -eq 0) 'Web started during interrupted restore'

  $envFile = Join-Path $services '.env'
  [IO.File]::WriteAllText($envFile, 'OTHER=keep')
  $journal = Join-Path $maintenanceRoot 'shared-index-switch.json'
  $statePath = Join-Path $maintenanceRoot 'shared-index-state.json'
  $switch = @{schemaVersion=1;id='tx';previous=@{nominatimVolume='nom-old';valhallaPath='route-old'};next=@{nominatimVolume='nom-new';valhallaPath='route-new'}}
  foreach ($committed in @($false,$true)) {
    Write-TerraSysMapJournal $journal $switch
    Set-TerraSysIndexPointers $envFile 'nom-new' 'route-new'
    if ($committed) { Write-TerraSysMapJournal $statePath @{switchId='tx'} }
    Repair-TerraSysIndexSwitch $root
    $label = if ($committed) { 'new' } else { 'old' }
    $config = @(Get-Content -LiteralPath $envFile)
    Assert-Recovery ($config.Count -eq 3 -and $config -contains 'OTHER=keep' -and
      $config -contains "NOMINATIM_VOLUME_NAME=nom-$label" -and $config -contains "VALHALLA_DATA_PATH=route-$label") 'Index switch recovered mixed pointers'
    Assert-Recovery (-not (Test-Path -LiteralPath $journal)) 'Recovered switch left its journal'
  }

  # Exercise worker functions without starting the polling loop.
  $tokens = $null
  $errors = $null
  $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'scripts/maintenance-worker.ps1'), [ref]$tokens, [ref]$errors)
  foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [Management.Automation.Language.FunctionDefinitionAst]) { . ([scriptblock]::Create($node.Extent.Text)) }
  }
  $mode = 'cleanup'
  Stop-JobCandidates fixture
  Assert-Recovery (-not ($observed -match '^volume rm')) 'Cleanup selected a configured but unmounted volume'
  $active = Join-Path $products 'demo.manifest.json'
  Write-TerraSysMapJournal $active @{source=@{sha256='demo-hash'}}
  $jobFile = Join-Path $jobsRoot 'rollback.json'
  $receipt = Join-Path $logsRoot 'rollback.result.json'
  Write-JsonFile $jobFile @{id='rollback';resourceId='demo';operation='region-pack';action='rollback';status='running';attempts=1;maxAttempts=1;targetManifestSha256=(Get-FileHash -LiteralPath $active).Hash}
  Write-JsonFile $receipt @{exitCode=0;succeeded=$true}
  Restore-InterruptedJobs
  Assert-Recovery ((Read-JsonFile $jobFile).status -eq 'succeeded' -and -not (Test-Path -LiteralPath $receipt)) 'Worker replayed a committed swap'
  Assert-Recovery (@(Get-ActiveJobs 'shared-capabilities').Count -eq 1) 'Rollback failed to schedule shared indexes'

  function Get-TerraSysExpandedCatalog { param($Root) return @{datasets=@(@{id='demo';bounds=@(118,32,119,33)})} }
  foreach ($dir in @($core,$routingDirectory)) {
    [IO.File]::WriteAllText((Join-Path $dir 'terrasys-core-latest.osm.pbf'), 'pbf')
  }
  $digest = (Get-FileHash (Join-Path $core 'terrasys-core-latest.osm.pbf')).Hash
  Write-JsonFile (Join-Path $core 'terrasys-core.manifest.json') @{product=@{sha256=$digest};inputs=@(@{id='demo';sha256='demo-hash'})}
  Remove-Item -LiteralPath $statePath -Force
  New-Item -ItemType Directory -Force -Path (Join-Path $root 'products/weather') | Out-Null
  Write-JsonFile (Join-Path $root 'products/weather/latest.geojson') @{
    features=@(@{geometry=@{type='Point';coordinates=@(118.23,32.45)};properties=@{regionId='demo';name='Town'}})
  }
  $register = { Register-TerraSysSharedIndexes $root $maintenanceRoot $routingDirectory nom route new-volume -Attempts 1 }
  $routeMount=Join-Path $root 'unrelated'
  Expect-Rejection $register 'Unexpected Valhalla routing mount'
  $routeMount = $routingDirectory
  if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
    Expect-Rejection { Resolve-TerraSysDockerHostPath '/unresolvable/path' } 'Unrecognized Docker host path'
    $routeMount='/run/desktop/mnt/host/' + $routingDirectory.Substring(0,1).ToLowerInvariant() + $routingDirectory.Substring(2).Replace('\','/')
    $mode='wrong-digest'
    Expect-Rejection $register 'different PBF'
  }
  $mode = 'broken-route'
  Expect-Rejection $register 'Route probe failed'
  Assert-Recovery (-not (Test-Path -LiteralPath $statePath)) 'Published invalid indexes'
  $mode = 'normal'
  & $register
  $verified = Read-JsonFile $statePath
  Assert-Recovery ($verified.active.nominatimVolume -eq 'new-volume' -and $verified.active.valhallaPath -eq $routingDirectory -and
    $verified.sourceSha256 -eq $digest -and $verified.status -eq 'active') 'Recovered state does not identify target mounts'
  Write-Host 'Recovery guards, worker replay, index activation and snapshot tests passed.'
}
finally {
  $parent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]@('\','/'))
  if ([IO.Path]::GetDirectoryName($root) -ne $parent -or [IO.Path]::GetFileName($root) -notmatch '^terrasys-recovery-checks-[a-f0-9]{32}$') { throw 'Unexpected fixture root' }
  if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
