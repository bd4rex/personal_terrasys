# Exercise real candidate construction, resume, switch, rollback and journal
# recovery. External services are replaced with file-backed fixtures.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$root = Join-Path ([IO.Path]::GetTempPath()) ('terrasys-index-' + [guid]::NewGuid().ToString('N'))
$scripts = Join-Path $root 'scripts'
$core = Join-Path $root 'raw/osm/china'
$published = Join-Path $core 'terrasys-core-latest.osm.pbf'
$publicManifest = Join-Path $core 'terrasys-core.manifest.json'
$regional = Join-Path $root 'raw/osm/demo.pbf'
$tiles = Join-Path $root 'products/tiles/pmtiles'
$active = Join-Path $root 'products/routing/valhalla'
$maintenance = Join-Path $root 'data/maintenance'
$guardPath = Join-Path $root 'data/restore-recovery/active.json'
$journal = Join-Path $maintenance 'shared-index-switch.json'
$statePath = Join-Path $maintenance 'shared-index-state.json'
$events = [Collections.Generic.List[string]]::new()
$fixtureContext = @{mode='';routing=$active;volume='old-volume'}
$fixtureContext.stamp = '20261212-010101'
function Assert-Index([bool]$Result, [string]$Message) { if (-not $Result) { throw $Message } }
function Expect-IndexFailure([scriptblock]$Action, [string]$Message) {
  try { & $Action | Out-Null }
  catch { if ($_.Exception.Message -match $Message) { return }; throw }
  throw "Missing failure: $Message"
}
function Get-Date {
  param([string]$Format)
  if ($Format) { return $fixtureContext.stamp }
  Microsoft.PowerShell.Utility\Get-Date
}
function docker {
  $global:LASTEXITCODE=0
  $events.Add($args -join ' ')
  switch ($args[0]) {
    'info' {return}
    'container' {return}
    'image' {return 'osmium'}
    'stop' {return}
    'rm' {return}
    'compose' {
      if ($fixtureContext.mode -eq 'activation') { $fixtureContext.mode=''; $global:LASTEXITCODE=1; return }
      if ($args -contains 'valhalla' -and $fixtureContext.mode -ne 'wrong-mount') {
        foreach ($line in Get-Content -LiteralPath $envFile) {
          if ($line -match '^VALHALLA_DATA_PATH=(.+)$') { $fixtureContext.routing=$Matches[1] }
          if ($line -match '^NOMINATIM_VOLUME_NAME=(.+)$') { $fixtureContext.volume=$Matches[1] }
        }
      }
      return
    }
    'inspect' {
      if ($args -contains '--format') { if ($args[2] -match 'Health') {return 'running|healthy'}; return 'running' }
      if ($args[1] -eq 'terrasys-valhalla') {
        return (@{Mounts=@(@{Destination='/custom_files';Source=$fixtureContext.routing})} | ConvertTo-Json -Depth 4)
      }
      return (@{Mounts=@(@{Destination='/var/lib/postgresql/16/main';Name=$fixtureContext.volume})} | ConvertTo-Json -Depth 4)
    }
    'run' {
      if ($args -contains 'sh') {
        Assert-Index ($args -contains "${regional}:/region.osm.pbf:ro" -and $args -contains '--pull=never' -and $args -contains 'none') 'Locality probe requires an offline, read-only source'
        return '{"features":[{"properties":{"place":"city","name":"Town"},"geometry":{"coordinates":[-149.9,61.21]}}]}'
      }
      if ($args -contains 'merge') { throw 'Single-region capability build attempted a merge' }
      if ($args -contains 'time-filter') {
        Assert-Index ($args -contains '/data/raw/osm/demo.pbf') 'Single-region build must read the verified extract'
        $destination = $args[[array]::IndexOf($args,'-o')+1]
        if ($destination -notlike "/data/runtime/index-rebuild/$($fixtureContext.stamp)/source/*") { throw 'Candidate touched published source' }
        [IO.File]::WriteAllText((Join-Path $root $destination.Substring(6)), 'new-core')
      }
      if ($args -contains 'force_rebuild=True') {
        $path = Join-Path $root "runtime/index-rebuild/$($fixtureContext.stamp)/candidate-valhalla"
        [IO.File]::WriteAllText((Join-Path $path 'valhalla_tiles.tar'), 'routing')
        [IO.File]::WriteAllText((Join-Path $path 'valhalla.json'), '{}')
      }
      return
    }
    'volume' {
      if ($args[1] -eq 'ls') { return }
      if ($args[1] -eq 'create') {
        $labels = @{}
        foreach ($arg in $args) {
          if ($arg -match '^(terrasys\..+?)=(.+)$') { $labels[$Matches[1]]=$Matches[2] }
        }
        $fixtureContext.volumeInfo=@{Name=$args[-1];Labels=$labels}
        return
      }
      if ($args[1] -eq 'inspect') { return ($fixtureContext.volumeInfo | ConvertTo-Json -Depth 4) }
      throw "Unexpected volume operation $args"
    }
    'exec' {
      if ($args[-1] -match '/reverse') {return '{"display_name":"town"}'}
      if ($args[-1] -match '/route') {return '{"trip":{"legs":[{}]}}'}
      if ($args -contains '--check-database' -and $fixtureContext.mode -eq 'validation') { $global:LASTEXITCODE=1 }
      return
    }
    default { throw "Unexpected Docker command $args" }
  }
}
try {
  foreach ($dir in @($scripts,$core,$tiles,$active,$maintenance,(Split-Path -Parent $guardPath),(Join-Path $root 'services'))) {
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
  }
  foreach ($name in @('map-version-utils','index-probes','index-candidate','shared-index-support','rebuild-shared-indexes','build-capability-source','recovery-checks')) {
    Copy-Item -LiteralPath (Join-Path $repo "scripts/$name.ps1") -Destination $scripts
  }
  'function Get-TerraSysExpandedCatalog { param($Root) return @{datasets=@(@{id="gf-us--alaska";bounds=@(-180,49.8089,180,72.98845);sourceProfile=@{mode="direct"}})} }' |
    Set-Content -LiteralPath (Join-Path $scripts 'catalog-utils.ps1')
  'if ($fixtureContext.mode -eq "sync") {throw "Simulated elevation failure"}' | Set-Content -LiteralPath (Join-Path $scripts 'sync-elevation.ps1')
  $prune = Join-Path $scripts 'prune-shared-index-versions.ps1'
  Copy-Item -LiteralPath (Join-Path $repo 'scripts/prune-shared-index-versions.ps1') -Destination $prune
  $envFile=Join-Path $root 'services/.env'
  'NOMINATIM_PASSWORD=fixture-only' | Set-Content -LiteralPath $envFile
  . (Join-Path $scripts 'shared-index-support.ps1')
  . (Join-Path $scripts 'catalog-utils.ps1')
  $id='gf-us--alaska'
  New-Item -ItemType Directory -Force -Path (Join-Path $root 'products/weather') | Out-Null
  $mapManifest=Join-Path $tiles "$id.manifest.json"
  [IO.File]::WriteAllText((Join-Path $tiles "$id.pmtiles"),'PMTiles-demo')
  [IO.File]::WriteAllText($regional, 'region')
  $hash = (Get-FileHash $regional).Hash
  Write-TerraSysMapJournal $mapManifest @{source=@{file='raw/osm/demo.pbf';sha256=$hash}}
  $probes = @(Get-TerraSysIndexProbes $root @(@{id=$id;sha256=$hash}))
  Assert-Index ($probes.Count -eq 1 -and $probes[0].choices[0].name -eq 'Town') 'Missing local PBF fallback when no weather catalog exists'
  Expect-IndexFailure { Get-TerraSysIndexProbes $root @(@{id=$id;sha256=('b'*64)}) } 'No local route sample'
  Write-TerraSysMapJournal (Join-Path $root 'products/weather/latest.geojson') @{
    features=@(@{geometry=@{type='Point';coordinates=@(-149.9,61.21)};properties=@{regionId=$id;name='Anchorage'}})
  }
  [IO.File]::WriteAllText($published, 'old-core')
  Write-TerraSysMapJournal $publicManifest @{version='original'}
  $oldHash=(Get-FileHash $published).Hash
  $oldManifest=(Get-FileHash $publicManifest).Hash
  $build=Join-Path $scripts 'rebuild-shared-indexes.ps1'
  [IO.File]::WriteAllText($guardPath,'{}')
  Expect-IndexFailure { & $build -ConfirmRebuild } 'RecoverInterrupted'
  Assert-Index (-not ($events -match '^compose ')) 'Interrupted restore permitted service startup'
  Remove-Item -LiteralPath $guardPath
  $fixtureContext.mode='sync'
  Expect-IndexFailure { & $build -ConfirmRebuild } 'Simulated elevation failure'
  Assert-Index ((Get-FileHash $published).Hash -eq $oldHash -and (Get-FileHash $publicManifest).Hash -eq $oldManifest) 'Early failure replaced source'
  $fixtureContext.stamp='20261212-010102'
  $fixtureContext.mode='validation'
  Expect-IndexFailure { & $build -ConfirmRebuild } 'Checking the Nominatim candidate database'
  $audit=Join-Path $root "runtime/index-rebuild/$($fixtureContext.stamp)"
  $archive=Join-Path $audit 'candidate-valhalla/valhalla_tiles.tar'
  $resume={ & $build -ConfirmRebuild -ResumeCandidateId $fixtureContext.stamp }
  $fixtureContext.mode=''
  [IO.File]::WriteAllText($archive,'stale')
  Expect-IndexFailure $resume 'archive changed'
  [IO.File]::WriteAllText($archive,'routing')
  $identity=$fixtureContext.volumeInfo.Labels.'terrasys.candidate'
  $fixtureContext.volumeInfo.Labels.'terrasys.candidate'='unrelated'
  Expect-IndexFailure $resume 'identity mismatch'
  $fixtureContext.volumeInfo.Labels.'terrasys.candidate'=$identity
  Write-TerraSysMapJournal $mapManifest @{source=@{sha256=('b'*64)}}
  Expect-IndexFailure $resume 'Map inputs changed'
  Write-TerraSysMapJournal $mapManifest @{source=@{sha256=$hash}}
  $fixtureContext.mode='activation'
  Expect-IndexFailure $resume 'Activating the validated'
  Assert-Index ((Get-FileHash $published).Hash -eq $oldHash -and (Get-FileHash $publicManifest).Hash -eq $oldManifest -and
    -not (Test-Path -LiteralPath $journal)) 'Rollback left inconsistent core files'
  # Crash after the source swap and before publishing the state.
  $tx=[guid]::NewGuid().ToString('N')
  $record=@{id=$tx;schemaVersion=1;candidateId=$fixtureContext.stamp;originalFiles=@(Save-TerraSysPreviousCore $root $audit $tx)
    previous=@{nominatimVolume='old-volume';valhallaPath=$active};next=@{nominatimVolume='next';valhallaPath='next'}}
  Write-TerraSysMapJournal $journal $record
  Set-TerraSysPublishedCore $root $record
  Repair-TerraSysIndexSwitch $root
  Assert-Index ((Get-FileHash $published).Hash -eq $oldHash -and (Get-FileHash $publicManifest).Hash -eq $oldManifest) 'Interrupted source recovery failed'
  $fixtureContext.mode='wrong-mount'
  Expect-IndexFailure $resume 'do not mount'
  Assert-Index (-not (Test-Path -LiteralPath $statePath)) 'Published an index with mismatched mounts'
  $fixtureContext.mode=''
  $expired = Join-Path $root 'products/routing/versions/20230101-000000'
  New-Item -ItemType Directory -Path $expired -Force | Out-Null
  & $resume
  $result=Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json
  Assert-Index ($result.sourceSha256 -eq (Get-FileHash $published).Hash -and
    $result.sourceSha256 -eq (Get-FileHash (Join-Path $result.active.valhallaPath 'terrasys-core-latest.osm.pbf')).Hash -and
    $result.probes[0].lon -lt -130 -and $result.probes[0].lat -gt 50) 'Published wrong version or Greenwich longitude for Alaska'
  Assert-Index (-not (Test-Path -LiteralPath $expired)) 'Automatic cleanup did not remove the expired managed version'
  $current = $result.active.valhallaPath
  New-Item -ItemType Directory -Path $expired -Force | Out-Null
  $fixtureContext.routing=$expired
  Expect-IndexFailure { & $prune -ConfirmPrune } 'disagree'
  $fixtureContext.routing=$current
  Set-TerraSysIndexPointers $envFile $fixtureContext.volume $expired
  Expect-IndexFailure { & $prune -ConfirmPrune } 'disagree'
  Assert-Index ((Test-Path -LiteralPath $current) -and (Test-Path -LiteralPath $expired)) 'Deleted a version while pointers disagreed'
  Set-TerraSysIndexPointers $envFile $fixtureContext.volume $current
  if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
    $fixtureContext.routing='/run/desktop/mnt/host/' + $current.Substring(0,1).ToLowerInvariant() + $current.Substring(2).Replace('\','/')
  }
  & $prune -ConfirmPrune | Out-Null
  Assert-Index ((Test-Path -LiteralPath (Join-Path $current 'valhalla_tiles.tar')) -and
    (Test-Path -LiteralPath $active) -and -not (Test-Path -LiteralPath $expired)) 'Cleanup removed a live or previous version'
  Write-Host 'Shared source isolation, identity, resume, rollback and regional probe tests passed.'
}
finally {
  $parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]@('\','/'))
  if ([IO.Path]::GetDirectoryName($root) -ne $parent -or [IO.Path]::GetFileName($root) -notmatch '^terrasys-index-[a-f0-9]{32}$') { throw 'Unexpected fixture directory.' }
  if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
