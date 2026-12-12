# All file operations are rooted in a disposable fixture. Docker is a test double.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$root = Join-Path ([IO.Path]::GetTempPath()) ('terrasys-map-checks-' + [guid]::NewGuid().ToString('N'))
. (Join-Path $repo 'scripts/carto-switch.ps1')
. (Join-Path $repo 'scripts/recovery-checks.ps1')
function Assert-MapBoundary([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Write-MapFixture([string]$Path, [string]$Content = 'fixture') {
  $file = Join-Path $root $Path
  New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force | Out-Null
  [IO.File]::WriteAllText($file, $Content)
}
function New-Version([string]$Stem, [string]$Label) {
  $source = Join-Path $root "raw/$Label.pbf"
  [IO.File]::WriteAllText($source, "source-$Label")
  $digest = (Get-FileHash -LiteralPath $source).Hash
  $relative = Save-TerraSysMapSource $root demo $source $digest
  $product = Join-Path $products "$Stem.pmtiles"
  $detailName = "demo.details.$Label.pmtiles"
  $details = Join-Path $products $detailName
  foreach ($path in @($product, $details)) {
    [IO.File]::WriteAllText("$path.tmp", "PMTiles-$Label")
    Move-Item -LiteralPath "$path.tmp" -Destination $path -Force
  }
  Write-TerraSysMapJournal (Join-Path $products "$Stem.manifest.json") @{
    source=@{file=$relative;sha256=$digest;sequenceNumber=$Label}
    product=@{bytes=(Get-Item -LiteralPath $product).Length;sha256=(Get-FileHash -LiteralPath $product).Hash}
    details=@{file=$detailName;bytes=(Get-Item -LiteralPath $details).Length;sha256=(Get-FileHash -LiteralPath $details).Hash}
  }
  return (Join-Path $root $relative)
}
function Publish-Version([string]$Label) {
  $null = New-Version demo.staged $Label
  Invoke-TerraSysMapActivation $products demo (Join-Path $products 'demo.staged.pmtiles') (Join-Path $products 'demo.staged.manifest.json')
  Remove-TerraSysUnusedMapDetails $products demo
}
function docker { throw 'Unexpected Docker operation.' }
try {
  $products = Join-Path $root 'products/tiles/pmtiles'
  $scripts = Join-Path $root 'scripts'
  $maintenanceRoot = Join-Path $root 'data/maintenance'
  $jobsRoot = Join-Path $maintenanceRoot 'jobs'
  $logsRoot = Join-Path $maintenanceRoot 'logs'
  $workerPath = Join-Path $maintenanceRoot 'worker.json'
  $stopPath = Join-Path $maintenanceRoot 'stop.request'
  $inventoryRevisionPath = Join-Path $maintenanceRoot 'revision.json'
  $utf8 = [Text.UTF8Encoding]::new($false)
  New-Item -ItemType Directory -Path $products,$scripts,$jobsRoot,$logsRoot,(Join-Path $root 'raw') -Force | Out-Null
  foreach ($name in @('region-pack.ps1','carto-switch.ps1','build-osm-carto.ps1','build-osm-carto-source.ps1','recovery-checks.ps1','map-version-utils.ps1','index-probes.ps1')) {
    Copy-Item -LiteralPath (Join-Path $repo "scripts/$name") -Destination $scripts
  }
  Write-MapFixture 'scripts/catalog-utils.ps1' 'function Get-TerraSysExpandedCatalog { param($Root) return @{datasets=@(@{id="demo";bounds=@(118,32,119,33)})} }'
  $active = Join-Path $products 'demo.manifest.json'
  $previous = Join-Path $products 'demo.previous.manifest.json'
  $archive = Join-Path $root 'raw/osm/map-versions/demo'
  $lock = Enter-TerraSysMapLock $products demo
  try {
    $a = New-Version demo.previous A
    $b = New-Version demo B
    Move-Item -LiteralPath $b -Destination "$b.unavailable"
    Publish-Version C
    Assert-MapBoundary ((Get-Content -LiteralPath $previous -Raw | ConvertFrom-Json).source.sequenceNumber -eq 'A') 'Lost the last rollback with a usable PBF'
    Invoke-TerraSysMapActivation $products demo -Rollback
    Assert-MapBoundary ((Get-Content -LiteralPath $active -Raw | ConvertFrom-Json).source.sequenceNumber -eq 'A') 'Could not restore A'
    $reader = Enter-TerraSysMapSourceRead $root
    try {
      Publish-Version D
      Publish-Version E
      Assert-MapBoundary (Test-Path -LiteralPath $a) 'Pruned a source while a derivative was reading it'
    }
    finally { $reader.Dispose() }
    $journal = Join-Path $products 'demo.activation.json'
    Write-TerraSysMapJournal $journal @{phase='pending'}
    Remove-TerraSysUnusedMapSources $products demo
    Assert-MapBoundary (Test-Path -LiteralPath $a) 'Pruned during interrupted activation'
    Remove-Item -LiteralPath $journal -Force
    $f = New-Version demo.staged F
    Remove-TerraSysUnusedMapSources $products demo
    Assert-MapBoundary ((Test-Path -LiteralPath $f) -and -not (Test-Path -LiteralPath $a)) 'Incorrect staged/unused source retention'
    Publish-Version G
    Publish-Version H
    $retained = @(Get-ChildItem -LiteralPath $archive -File -Filter '*.osm.pbf')
    Assert-MapBoundary ($retained.Count -eq 2 -and (Test-Path -LiteralPath "$b.unavailable")) 'Expected exactly the active and rollback PBFs, without deleting unrelated files'
    foreach ($file in @($active, $previous)) {
      Assert-TerraSysMapSource $products (Get-Content -Raw -LiteralPath $file | ConvertFrom-Json)
    }
  }
  finally { $lock.Dispose() }

  # Use the real worker functions, with a synchronous child and controlled
  # timing around receipt publication, cancellation and enqueue failures.
  $tokens = $null
  $errors = $null
  $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'scripts/maintenance-worker.ps1'), [ref]$tokens, [ref]$errors)
  $definitions = $ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Extent.Text }
  $functions = Join-Path $scripts 'worker-functions.ps1'
  [IO.File]::WriteAllLines($functions, [string[]]$definitions, [Text.UTF8Encoding]::new($true))
  . $functions
  function Stop-ProcessTree { param($ProcessId) }
  function Start-Process {
    $invocation = Read-JsonFile $invocationPath
    $values = @{}
    foreach ($property in $invocation.parameters.PSObject.Properties) { $values[$property.Name] = $property.Value }
    & $invocation.script @values | Out-Null
    if ($jobId -ne 'lost') { Write-JsonFile $invocation.resultFile @{exitCode=0;succeeded=$true} }
    if ($jobId -eq 'late') { [IO.File]::WriteAllText((Join-Path $jobsRoot 'late.cancel'), '') }
    $child = [pscustomobject]@{Id=1;HasExited=($jobId -ne 'late')}
    $child | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { $this.HasExited = $true; return $true }
    $child | Add-Member -MemberType ScriptMethod -Name Refresh -Value {}
    return $child
  }
  function Run-Rollback([string]$Name, [string]$Hash, [string]$Origin = '') {
    $path = Join-Path $jobsRoot "$Name.json"
    Write-JsonFile $path @{id=$Name;operation='region-pack';resourceId='demo';action='rollback';status='queued';maxAttempts=1;targetManifestSha256=$Hash;followUpOriginId=$Origin}
    Invoke-MaintenanceJob (Get-Item -LiteralPath $path) (Read-JsonFile $path)
    return Read-JsonFile $path
  }
  $target = (Get-FileHash -LiteralPath $previous).Hash
  $late = Run-Rollback late $target
  Assert-MapBoundary ($late.status -eq 'succeeded' -and $late.rollbackCommitted) 'Late cancellation hid the committed rollback'
  $queued = @(Get-ChildItem -LiteralPath $jobsRoot -Filter '*.json' | ForEach-Object { Read-JsonFile $_.FullName } | Where-Object { $_.trigger })
  Assert-MapBoundary ($queued.Count -eq 5) 'Late cancellation skipped follow-ups'
  foreach ($entry in $queued) {
    $entry.status = 'succeeded'
    Write-JsonFile (Join-Path $jobsRoot "$($entry.id).json") $entry
  }
  $lost = Run-Rollback lost $target late
  Assert-MapBoundary ($lost.status -eq 'succeeded' -and (Get-FileHash -LiteralPath $active).Hash -eq $target) 'Missing receipt reversed a committed rollback'
  Assert-MapBoundary (@(Get-ChildItem -LiteralPath $jobsRoot -Filter '*.json').Count -eq 7) 'Retry duplicated completed derivatives'
  $target = (Get-FileHash -LiteralPath $previous).Hash
  $failed = & {
    function Add-RegionFollowUpJobs { param($PackId, $OriginId) throw 'Injected follow-up failure' }
    Run-Rollback failed $target
  }
  Assert-MapBoundary ($failed.status -eq 'failed' -and $failed.rollbackCommitted -and (Test-Path -LiteralPath (Join-Path $logsRoot 'failed.result.json'))) 'Lost committed target after enqueue failure'
  $retried = Run-Rollback retry $target failed
  Assert-MapBoundary ($retried.status -eq 'succeeded' -and (Get-FileHash -LiteralPath $active).Hash -eq $target) 'Retry did not preserve target'
  Assert-MapBoundary (@(Get-ActiveJobs 'shared-capabilities').Count -eq 1) 'Retry did not schedule missing work'

  # Carto can start API readers too. Guard it even on a no-op rebuild.
  $cartoScript = Join-Path $scripts 'build-osm-carto.ps1'
  Write-MapFixture 'data/restore-recovery/active.json' '{}'
  $errorText = ''
  try { & $cartoScript } catch { $errorText = $_.Exception.Message }
  Assert-MapBoundary ($errorText -match 'RecoverInterrupted') 'Carto bypassed restore guard'
  Remove-Item -LiteralPath (Join-Path $root 'data/restore-recovery/active.json') -Force
  $external = @('simplified-water-polygons-split-3857.zip','water-polygons-split-3857.zip','antarctica-icesheet-polygons-3857.zip','antarctica-icesheet-outlines-3857.zip','ne_110m_admin_0_boundary_lines_land.zip')
  foreach ($name in $external) { Write-MapFixture "raw/osm/carto/external/$name" }
  Write-MapFixture 'services/.env' 'OSM_CARTO_VOLUME_NAME=old-volume'
  Write-MapFixture 'services/docker-compose.override.yml'
  Write-MapFixture 'data/osm-carto-tiles/old.tile'
  Write-MapFixture 'config/osm-carto/external-data.local.yml'
  Write-MapFixture 'services/osm-carto-apache.conf'
  Write-MapFixture 'scripts/osm-carto-import-local.sh'
  Write-MapFixture 'scripts/download-osm-carto-sources.ps1' '# stub'
  Write-MapFixture 'raw/osm/carto/installed-regions.osm.pbf' 'old-source'
  Write-MapFixture 'products/weather/latest.geojson' '{"features":[{"properties":{"regionId":"demo","name":"test"},"geometry":{"type":"Point","coordinates":[118.12,32.12]}}]}'
  Write-MapFixture 'products/osm-carto/osm-carto.manifest.json' '{"source":{"file":"raw/osm/carto/installed-regions.osm.pbf","sha256":"old"}}'
  $calls = [Collections.Generic.List[string]]::new()
  function docker {
    $global:LASTEXITCODE = 0
    $calls.Add($args -join ' ')
    switch ($args[0]) {
      'info' { return }
      'ps' { if ($args -contains 'volume=terrasys_osm_carto_candidate_20261212-123456-01234567') { return 'face12345678' }; return }
      'image' { return 'fixture-image' }
      'volume' { if ($args[1] -eq 'ls') { return 'old-volume' }; return }
      'compose' {
        if ($args -notcontains (Join-Path $root 'services/docker-compose.override.yml')) { throw 'Missing recovery override' }
        if ($mode -eq 'fail-api' -and $args -contains 'api' -and $args -notcontains '--wait') { $global:LASTEXITCODE = 1 }
        return
      }
      'inspect' {
        if ($args -contains '--format') { return 'running|healthy' }
        return '[{"Mounts":[{"Destination":"/data/database","Name":"old-volume"}]}]'
      }
      'run' {
        if ($args -contains 'merge') { throw 'Single-region Carto build attempted a merge' }
        if ($args -contains 'time-filter') { Write-MapFixture 'raw/osm/carto/installed-regions.staged.osm.pbf' 'candidate-source' }
        if ($args[-1] -like 'du -sb*') { return '12000' }
        if ($args -contains '-d') {
          $staged = Get-ChildItem -Force -Directory -LiteralPath (Join-Path $root 'data') -Filter '.osm-carto-*.staged' | Select-Object -First 1
          [IO.File]::WriteAllText((Join-Path $staged.FullName 'new.tile'), 'new')
        }
        return
      }
      'exec' { if ($args -contains 'stat') { return '8192' }; return '200' }
      'rm' { return }
      default { throw "Unexpected Docker call $args" }
    }
  }
  $mode = 'fail-api'
  $errorText = ''
  try { & $cartoScript -ForceImport | Out-Null } catch { $errorText = $_.Exception.Message }
  Assert-MapBoundary ($errorText -match 'Carto service change failed') "Unexpected injected error $errorText"
  $paths = Get-TerraSysCartoPaths $root ([guid]::NewGuid().ToString('N'))
  Assert-MapBoundary ((Get-Content -LiteralPath $paths.Env) -contains 'OSM_CARTO_VOLUME_NAME=old-volume') 'Original Carto volume not restored'
  Assert-MapBoundary ((Read-JsonFile $paths.Manifest).source.sha256 -eq 'old') 'Original Carto manifest not restored'
  Assert-MapBoundary ((Get-Content -Raw -LiteralPath (Join-Path $root (Read-JsonFile $paths.Manifest).source.file)) -eq 'old-source') 'Carto changed the original PBF during candidate build'
  Assert-MapBoundary ((Test-Path -LiteralPath (Join-Path $paths.Cache 'old.tile')) -and -not (Test-Path -LiteralPath $paths.Journal)) 'Original Carto cache not restored'
  Assert-MapBoundary ($calls -notcontains 'volume rm old-volume' -and [bool]($calls -match 'compose .*--wait')) 'Did not reconcile previous Carto installation'
  # Host exit between directory renames. A second recovery is a no-op.
  $tx = [guid]::NewGuid().ToString('N')
  $paths = Get-TerraSysCartoPaths $root $tx
  Copy-Item -LiteralPath $paths.Manifest -Destination $paths.Saved
  Write-TerraSysMapJournal $paths.Journal @{schemaVersion=1;id=$tx;hadManifest=$true;previousVolume='old-volume';nextVolume='candidate'}
  [IO.Directory]::Move($paths.Cache, $paths.Previous)
  Repair-TerraSysCartoSwitch $root
  Repair-TerraSysCartoSwitch $root
  Assert-MapBoundary (Test-Path -LiteralPath (Join-Path $paths.Cache 'old.tile')) 'Interrupted cache swap lost original tiles'
  $tx = [guid]::NewGuid().ToString('N')
  $paths = Get-TerraSysCartoPaths $root $tx
  Copy-Item -LiteralPath $paths.Manifest -Destination $paths.Saved
  Write-TerraSysMapJournal $paths.Journal @{
    schemaVersion=1;id=$tx;hadManifest=$true;previousVolume='terrasys_osm_carto_data';previousReady=$false
    restoreDefault=$true;nextVolume='terrasys_osm_carto_candidate_20261212-123456-01234567'
  }
  Repair-TerraSysCartoSwitch $root
  Assert-MapBoundary ($calls -contains 'rm -f face12345678' -and -not ((Get-Content $paths.Env) -match '^OSM_CARTO_VOLUME_NAME=')) 'Failed first install left an active candidate'
  Set-TerraSysCartoSetting $paths.Env OSM_CARTO_VOLUME_NAME old-volume
  $mode = 'success'
  $calls.Clear()
  & $cartoScript -ForceImport -MaintenanceJobId carto-test | Out-Null
  $result = Read-JsonFile $paths.State
  Assert-MapBoundary ($result.source -match 'installed-regions\.[a-f0-9]{64}\.osm\.pbf$' -and
    (Get-Content -Raw -LiteralPath (Join-Path $root $result.source)) -eq 'candidate-source') 'Carto committed an unversioned source'
  Assert-MapBoundary ($result.activeVolume -like 'terrasys_osm_carto_candidate_*' -and $result.jobId -eq 'carto-test') 'Carto switch result missing'
  Assert-MapBoundary ((Get-Content -LiteralPath $paths.Env) -contains "OSM_CARTO_VOLUME_NAME=$($result.activeVolume)" -and
    $calls -notcontains "volume rm $($result.activeVolume)") 'Carto detached its newly committed volume'
  Assert-MapBoundary ((Test-Path -LiteralPath (Join-Path $paths.Cache 'new.tile')) -and
    -not (Test-Path -LiteralPath (Join-Path $paths.Cache 'old.tile')) -and
    -not (Test-Path -LiteralPath $paths.Journal)) 'Committed Carto cache is incomplete'
  Write-Host 'Map rollback, source retention, late cancellation and Carto recovery passed.'
}
finally {
  $expected = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]@('\','/'))
  if ([IO.Path]::GetDirectoryName($root) -ne $expected -or [IO.Path]::GetFileName($root) -notmatch '^terrasys-map-checks-[a-f0-9]{32}$') { throw 'Invalid test directory.' }
  if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
