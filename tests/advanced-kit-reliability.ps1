# Exercise the actual create, verify, refresh, prepare and prune scripts without a Docker daemon.
$ErrorActionPreference='Stop'
$repo=Split-Path -Parent $PSScriptRoot
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('terrasys-cold-kit-'+[guid]::NewGuid().ToString('N'))
$kitRoot=Join-Path $fixture 'offline-kit'
function Write-KitFixture([string]$Relative,[string]$Text='fixture') {
  $name=Join-Path $fixture $Relative
  New-Item -ItemType Directory -Force -Path (Split-Path -Parent $name) | Out-Null
  [IO.File]::WriteAllText($name,$Text)
}
try {
$contract=Get-Content -LiteralPath (Join-Path $repo 'config/offline-kit.json') -Raw | ConvertFrom-Json
foreach ($dir in $contract.projectDirectories) { New-Item -ItemType Directory -Path (Join-Path $fixture $dir) -Force | Out-Null }
foreach($name in @($contract.requiredFiles)+@($contract.rootFiles)+@('scripts/create-offline-kit.ps1','scripts/prune-offline-kits.ps1','scripts/build-world-overview-vector.ps1','docs/OFFLINE_RECOVERY.md','scripts/refresh-offline-kit.ps1')) {
  $dest=Join-Path $fixture $name
  New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
  Copy-Item -LiteralPath (Join-Path $repo $name) -Destination $dest -Force
}
$worldCatalog='{"datasets":[{"id":"demo","url":"/tiles/demo.pmtiles","manifestUrl":"/tiles/demo.manifest.json","sourceProfile":{"snapshotUrl":"mock"},"bounds":[118,32,119,33]}]}'
Write-KitFixture 'web/config/map-catalog.json' '{"datasets":[]}'
Write-KitFixture 'web/config/region-catalog.json' '{"datasets":[],"sourceProfiles":{},"groups":[]}'
Write-KitFixture 'web/config/world-region-catalog.json' $worldCatalog
Write-KitFixture 'web/config/world-region-source-overrides.json' '{"schemaVersion":1,"datasets":{}}'
Write-KitFixture 'scripts/backup-terrasys.ps1' 'param([switch]$PassThru) Get-Item -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) "backups/fake")'
Write-KitFixture 'backups/fake/terrasys.dump' ('F'*2048)
Write-KitFixture 'backups/fake/manifest.json' (@{Path='terrasys.dump';Bytes=2048;SHA256=(Get-FileHash -LiteralPath (Join-Path $fixture 'backups/fake/terrasys.dump')).Hash}|ConvertTo-Json)
foreach($file in @('raw/osm/china/china-latest.osm.pbf','raw/osm/china/china.state.txt','raw/osm/polygons/test.poly','raw/planetiler-sources/manifest.json','raw/natural-earth/data','raw/osm/carto/base.pbf','products/nautical/seamarks.geojson','products/nautical/nautical.manifest.json','products/weather/latest.geojson','products/weather/weather.manifest.json','products/encyclopedia/encyclopedia.manifest.json','products/encyclopedia/travel-guide.manifest.json','products/encyclopedia/wikipedia_zh_all_mini_2026-05.zim','products/encyclopedia/wikivoyage_zh_all_maxi_2026-06.zim','raw/osm/china/terrasys-core-latest.osm.pbf','web/assets/overview/overview.manifest.json','products/elevation/N31/N31E120.hgt')) {
 Write-KitFixture $file
}
foreach ($item in @(@('web/assets/overview/gray-earth.jpg',1048577),@('web/assets/overview/world-overview.pmtiles',128),@('products/elevation/N31/N31E120.hgt',2884802))) {
  [IO.File]::WriteAllBytes((Join-Path $fixture $item[0]), [byte[]]::new($item[1]))
}
$cartoHash = (Get-FileHash -LiteralPath (Join-Path $fixture 'raw/osm/carto/base.pbf')).Hash
foreach ($pair in @(@('encyclopedia','wikipedia_zh_all_mini_2026-05.zim'),@('travel-guide','wikivoyage_zh_all_maxi_2026-06.zim'))) {
  $relative = 'products/encyclopedia/' + $pair[1]
  $file = Join-Path $fixture $relative
  Write-KitFixture "products/encyclopedia/$($pair[0]).manifest.json" (@{file=$relative;bytes=(Get-Item -LiteralPath $file).Length;sha256=(Get-FileHash -LiteralPath $file).Hash}|ConvertTo-Json)
}
function Set-CartoInput([string]$Digest) {
  Write-KitFixture 'products/osm-carto/osm-carto.manifest.json' (@{
    source=@{file='raw/osm/carto/base.pbf';sha256=$cartoHash;regions=@('demo');inputs=@(@{id='demo';sha256=$Digest})}
  } | ConvertTo-Json -Depth 6)
}
Write-KitFixture 'products/weather/latest.geojson' '{"type":"FeatureCollection","features":[{"geometry":{"type":"Point","coordinates":[118.2,32.3]},"properties":{"regionId":"demo","name":"Town"}}]}'
Write-KitFixture 'products/nautical/seamarks.geojson' '{"type":"FeatureCollection","features":[]}'
foreach ($overlay in @(@('weather/weather.manifest.json','weather/latest.geojson','locations',1),@('nautical/nautical.manifest.json','nautical/seamarks.geojson','features',0))) {
  $path = Join-Path $fixture ('products/'+$overlay[1])
  $metadata = @{bytes=(Get-Item -LiteralPath $path).Length;sha256=(Get-FileHash -LiteralPath $path).Hash}
  $metadata[$overlay[2]]=$overlay[3]
  Write-KitFixture ('products/'+$overlay[0]) ($metadata | ConvertTo-Json)
}
$coreHash=(Get-FileHash -LiteralPath (Join-Path $fixture 'raw/osm/china/terrasys-core-latest.osm.pbf')).Hash
Write-KitFixture 'raw/osm/demo.pbf' 'source'
Write-KitFixture 'products/tiles/pmtiles/demo.pmtiles' 'PMTiles-base'
Write-KitFixture 'products/tiles/pmtiles/demo.details.hash.pmtiles' 'PMTiles-detail'
$mapHash = (Get-FileHash (Join-Path $fixture 'raw/osm/demo.pbf')).Hash
Write-KitFixture 'products/tiles/pmtiles/demo.manifest.json' (@{
  source=@{file='raw/osm/demo.pbf';sha256=$mapHash}
  product=@{bytes=12;sha256=(Get-FileHash (Join-Path $fixture 'products/tiles/pmtiles/demo.pmtiles')).Hash}
  details=@{file='products/tiles/pmtiles/demo.details.hash.pmtiles';bytes=14;sha256=(Get-FileHash (Join-Path $fixture 'products/tiles/pmtiles/demo.details.hash.pmtiles')).Hash}
} | ConvertTo-Json -Depth 5)
$inputs=@(@{id='demo';sha256=$mapHash})
Set-CartoInput $mapHash
$routing=Join-Path $fixture 'products/routing/valhalla'
Write-KitFixture 'raw/osm/china/terrasys-core.manifest.json' (@{inputs=$inputs;product=@{sha256=$coreHash}} | ConvertTo-Json -Depth 5)
Write-KitFixture 'data/maintenance/shared-index-state.json' (@{
  strategy='blue-green';status='active';active=@{nominatimVolume='nom-data';valhallaPath=$routing}
  lastBuildMapAvailable=$true;inputs=$inputs;sourceSha256=$coreHash
} | ConvertTo-Json -Depth 5)
Write-KitFixture 'data/maintenance/map-pack-state.json' '{"disabledPackIds":[]}'
foreach($file in @('terrasys-core-latest.osm.pbf','valhalla_tiles.tar','valhalla.json','admins.sqlite','timezones.sqlite','default_speeds.json','file_hashes.txt')){Write-KitFixture "products/routing/valhalla/$file"}
$invocations=[Collections.Generic.List[string]]::new()
$engine=@{restored=$false;tags=@{};overview=$false;archive=$false;wrongId=$false}
$fixtureId='sha256:'+('d'*64)
$planetilerId='sha256:'+('c'*64)
function docker {
  $global:LASTEXITCODE=0
  $invocations.Add(($args[0..1] -join ' '))
  switch ($args[0]) {
    'exec' {
      if ($args[-1] -match '/route\?') {return '{"trip":{"legs":[{}]}}'}
      if ($args[-1] -match '/reverse\?') {return '{"display_name":"Town"}'}
      return
    }
    'stop' {if ($failStop){$global:LASTEXITCODE=1} else { $script:stopped=$true }; return}
    'start' {$script:stopped=$false;return}
    'inspect' {
      if ($args -contains '--format') {
        if ($script:stopped) {return '{"Running":false,"Status":"exited","ExitCode":0,"FinishedAt":"test"}'}
        return '{"Running":true,"Status":"running","Health":{"Status":"healthy"}}'
      }
      if ($args[1] -eq 'terrasys-valhalla') { return (@{Mounts=@(@{Destination='/custom_files';Source=$routing})}|ConvertTo-Json -Depth 5) }
      return '[{"Mounts":[{"Destination":"/var/lib/postgresql/16/main","Name":"nom-data"},{"Destination":"/data/database","Name":"carto-data"}]}]'
    }
    'run' {
      if ($args -contains 'generate-custom') {
        if ($args -notcontains $planetilerId -or $args -notcontains '--download=false') { throw "World overview did not use the archived tool or data." }
        $engine.overview=$true
        $bytes = [byte[]]::new(1048577)
        [Text.Encoding]::ASCII.GetBytes('PMTiles').CopyTo($bytes,0)
        [IO.File]::WriteAllBytes((Join-Path $fixture 'web/assets/overview/world-overview.staged.pmtiles'),$bytes)
        return
      }
      if ($engine.restored -and $args -notcontains $fixtureId) { throw 'Snapshot tried to pull PostGIS.' }
      $backupBind=$args | Where-Object {$_ -like '*:/backup'}
      $folder=$backupBind.Substring(0,$backupBind.Length-8)
      $archiveName=[IO.Path]::GetFileName($args[-2])
      if (-not $folder.StartsWith($kitRoot + [IO.Path]::DirectorySeparatorChar)){ throw 'Unexpected archive path' }
      [IO.File]::WriteAllText((Join-Path $folder $archiveName),'fake-volume')
      return
    }
    'load' { $engine.restored=$true; return }
    'image' {
      $ref = [string]$args[-1]
      if ($args[1] -eq 'tag') { $engine.tags[$ref]=$args[2];return }
      if ($args[1] -ne 'inspect') { throw "Unexpected Docker image command: $args" }
      if (-not $engine.restored) {
        if ($ref -eq $contract.images.planetiler) { return $planetilerId }
        return $fixtureId
      }
      if ($engine.tags.ContainsKey($ref)) { return $engine.tags[$ref] }
      if ($ref -eq $fixtureId) { return $ref }
      if ($ref -eq $planetilerId) {
        if ($engine.wrongId) { return $fixtureId }
        return $ref
      }
      if ($ref -match '@sha256:') { throw "Unavailable repository digest: $ref" }
      $global:LASTEXITCODE=1; return
    }
    'save' {
      if (-not $args[2].StartsWith($kitRoot + [IO.Path]::DirectorySeparatorChar)) { throw 'Unexpected image path' }
      if ($args.Count -ne 5 -or $args -notcontains $fixtureId -or $args -notcontains $planetilerId) { throw 'Export did not use the two inspected image identities.' }
      if ($engine.restored) { $engine.archive=$true }
      [IO.File]::WriteAllText($args[2],'fake-image')
      return
    }
    default { throw "Unexpected operation $($args[0])" }
  }
}
function Get-Date {
  param([string]$Format)
  if ($Format) {return $fixtureStamp}
  Microsoft.PowerShell.Utility\Get-Date
}
# Keep the real free-space guard independent of the CI runner's available disk.
New-Item -ItemType Directory -Force -Path (Join-Path $kitRoot '0000-fixture') | Out-Null
Write-KitFixture 'offline-kit/0000-fixture/manifest.json' '[]'
$create=Join-Path $fixture 'scripts/create-offline-kit.ps1'
$verify=Join-Path $fixture 'scripts/verify-offline-kit.ps1'
$restore=Join-Path $fixture 'scripts/restore-offline-kit.ps1'
$fixtureStamp='20261212-000001'
$failStop=$false
& $create | Out-Null
$old=Join-Path $kitRoot $fixtureStamp
$oldResult=& $verify -KitDirectory $old
if ($oldResult.Capabilities -notcontains 'verified-zim' -or $oldResult.Capabilities -notcontains 'usable-elevation') {
  throw 'The completed backup did not record its verified data capabilities.'
}
$destination=Join-Path $fixture 'restored'
& $restore -KitDirectory $old -TargetDirectory $destination -SkipImageLoad -PrepareOnly | Out-Null
if (-not $oldResult.RebuildReady -or -not (Test-Path -LiteralPath (Join-Path $destination 'data/maintenance/validate-shared-index.json')) -or
    (Test-Path -LiteralPath (Join-Path $destination 'data/maintenance/shared-index-state.json'))) { throw 'Target validation was skipped or source pointers leaked.' }
$evidence=Join-Path $old 'payload/TerraSys/shared-index-snapshot.json'
$originalHash=(Get-FileHash -LiteralPath $evidence).Hash
$probe = (Get-Content -Raw -LiteralPath $evidence | ConvertFrom-Json).probes[0]
if ($probe.id -ne 'demo' -or $probe.lon -ne 118.2 -or $probe.sha256 -ne $mapHash) { throw 'Regional probes were not archived.' }
Write-KitFixture 'data/maintenance/map-pack-state.json' '{"disabledPackIds":["demo"]}'
Write-KitFixture 'web/config/world-region-catalog.json' ($worldCatalog.Replace('demo','demo-renamed'))
Write-KitFixture 'web/config/world-region-source-overrides.json' '{"schemaVersion":1,"datasets":{"demo-renamed":{"name":"new"}}}'
& (Join-Path $fixture 'scripts/refresh-offline-kit.ps1') -KitDirectory $old -SkipDockerImages | Out-Null
if ((Get-FileHash -LiteralPath $evidence).Hash -ne $originalHash -or
    (Get-Content -Raw -LiteralPath (Join-Path $old 'payload/TerraSys/data/maintenance/map-pack-state.json')) -match 'demo') {
  throw 'Refresh mixed old index archives with new source state.'
}
Write-KitFixture 'data/maintenance/map-pack-state.json' '{"disabledPackIds":[]}'
. (Join-Path $fixture 'scripts/catalog-utils.ps1')
$archivedCatalog=Get-TerraSysExpandedCatalog (Join-Path $old 'payload/TerraSys')
if ($archivedCatalog.datasets.Count -ne 1 -or $archivedCatalog.datasets[0].id -ne 'demo') { throw 'Refresh replaced archived region catalog or overrides.' }
Write-KitFixture 'web/config/world-region-catalog.json' $worldCatalog
Write-KitFixture 'web/config/world-region-source-overrides.json' '{"schemaVersion":1,"datasets":{}}'
$fixtureStamp='20261212-000002'
& $create -IncludeOsmCartoIndex $false | Out-Null
$partial=Join-Path $kitRoot $fixtureStamp
if ((& $verify -KitDirectory $partial).RebuildReady -or -not (Test-Path -LiteralPath $old)) {
  throw 'A partial advanced kit replaced the last Carto snapshot.'
}
$fixtureStamp='20261212-000003'
$failStop=$true
$invocations.Clear()
$failed=$false
try { & $create | Out-Null } catch { $failed=$_.Exception.Message -match 'Could not stop' }
if (-not $failed -or ($invocations -match '^run ') -or (Test-Path -LiteralPath (Join-Path $kitRoot "$fixtureStamp/verification.json"))) {
  throw 'Failed stop permitted archive or verification.'
}
$failStop=$false
$fixtureStamp='20261212-000003a'
$zim=Join-Path $fixture 'products/encyclopedia/wikipedia_zh_all_mini_2026-05.zim'
Rename-Item -LiteralPath $zim -NewName 'wikipedia_zh_all_mini_2026-10.zim'
$failed=$false
try { & $create | Out-Null } catch { $failed=$_.Exception.Message -match 'missing or incomplete' }
if (-not $failed -or -not (Test-Path -LiteralPath $old)) { throw 'Missing required ZIM displaced a complete snapshot.' }
Rename-Item -LiteralPath (Join-Path $fixture 'products/encyclopedia/wikipedia_zh_all_mini_2026-10.zim') -NewName ([IO.Path]::GetFileName($zim))
$fixtureStamp='20261212-000003b'
$grid=Join-Path $fixture 'products/elevation/N31/N31E120.hgt'
[IO.File]::WriteAllBytes($grid,[byte[]]::new(0))
& $create | Out-Null
if ((& $verify -KitDirectory (Join-Path $kitRoot $fixtureStamp)).RebuildReady -or -not (Test-Path -LiteralPath $old)) {
  throw 'Unusable elevation replaced the last usable advanced snapshot.'
}
[IO.File]::WriteAllBytes($grid,[byte[]]::new(2884802))
$fixtureStamp='20261212-000003c'
Write-KitFixture 'raw/osm/carto/base.pbf' 'candidate'
$failed=$false
try { & $create | Out-Null } catch { $failed=$_.Exception.Message -match 'Carto source does not match' }
if (-not $failed -or -not (Test-Path -LiteralPath $old)) { throw 'Mismatched Carto snapshot displaced valid kit.' }
Write-KitFixture 'raw/osm/carto/base.pbf'
function Assert-PartialKit([string]$Reason,[string]$Missing) {
  & $create | Out-Null
  $current=& $verify -KitDirectory (Join-Path $kitRoot $fixtureStamp)
  if ($current.RebuildReady -or $current.AdvancedReady -or $current.Capabilities -contains $Missing -or -not (Test-Path -LiteralPath $old)) {
    throw "Insufficient $Reason checks displaced the original complete kit."
  }
}
$fixtureStamp='20261212-000003d'
[IO.File]::WriteAllText($zim,'x')
Assert-PartialKit 'truncated Wikipedia' 'verified-zim'
[IO.File]::WriteAllText($zim,'fixture')
$fixtureStamp='20261212-000003e'
$travel=Join-Path $fixture 'products/encyclopedia/wikivoyage_zh_all_maxi_2026-06.zim'
[IO.File]::WriteAllText($travel,'changed')
Assert-PartialKit 'same-size travel guide corruption' 'verified-zim'
[IO.File]::WriteAllText($travel,'fixture')
$fixtureStamp='20261212-000003f'
$void = [byte[]]::new(2884802)
for($index=0;$index -lt $void.Length;$index+=2){$void[$index]=128}
[IO.File]::WriteAllBytes($grid,$void)
Assert-PartialKit 'all-void elevation' 'usable-elevation'
[IO.File]::WriteAllBytes($grid,[byte[]]::new(2884802))
if ($oldResult.ElevationProbe.lon -ne 120.1 -or $oldResult.ElevationProbe.lat -ne 31.9) { throw 'Zero elevation was rejected.' }
$fixtureStamp='20261212-000003g'
Set-CartoInput ('c'*64)
Assert-PartialKit 'stale Carto region' 'carto'
Set-CartoInput $mapHash
$fixtureStamp='20261212-000004'
$failStop=$false
& $create | Out-Null
if ((Test-Path -LiteralPath $old) -or (Test-Path -LiteralPath $partial)) { throw 'Equivalent replacement did not allow normal retention.' }
# A cold engine can retain only image config IDs after docker load.
$goodKit=Join-Path $kitRoot $fixtureStamp
. (Join-Path $fixture 'scripts/recovery-images.ps1')
. (Join-Path $fixture 'scripts/map-version-utils.ps1')
. (Join-Path $fixture 'scripts/offline-kit-support.ps1')
$info=Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $goodKit 'kit-info.json') | ConvertFrom-Json
$loaded=Initialize-TerraSysRecoveryImages -Kit $goodKit -Info $info -Verification (& $verify -KitDirectory $goodKit) -Restore
Set-TerraSysRecoveryImages -Root $fixture -Images $loaded -RecoveryId 'fixture'
if ($engine.tags['terrasys-osmium:1'] -ne $fixtureId -or $engine.tags['terrasys-api:1'] -ne $fixtureId) { throw 'Local tools were not tagged.' }
Write-KitFixture 'raw/planetiler-sources/natural_earth_vector.gpkg.zip'
Write-KitFixture 'web/assets/overview/overview.manifest.json' '{"sourceUrls":[]}'
& (Join-Path $fixture 'scripts/build-world-overview-vector.ps1') | Out-Null
if (-not $engine.overview) { throw 'Offline overview was not built.' }
$engine.wrongId=$true
$rejected=$false
try { Get-TerraSysToolImage $fixture planetiler | Out-Null } catch { $rejected=$_.Exception.Message -match 'changed recovered image' }
if (-not $rejected) { throw 'An altered local tool ID was accepted.' }
$engine.wrongId=$false
$fixtureStamp='20261212-000005'
& $create | Out-Null
$repacked=Join-Path $kitRoot $fixtureStamp
if (-not $engine.archive -or -not (& $verify -KitDirectory $repacked).RebuildReady) { throw 'Repacking on a restored host failed.' }
$engine.archive=$false
& (Join-Path $fixture 'scripts/refresh-offline-kit.ps1') -KitDirectory $repacked | Out-Null
if (-not $engine.archive -or -not (& $verify -KitDirectory $repacked).RebuildReady) { throw 'Image refresh on a restored host failed.' }
Write-Host 'Advanced offline-kit snapshots, recovery evidence, tools, refresh and retention tests passed.'
}
finally {
  $parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]@('\','/'))
  if ([IO.Path]::GetDirectoryName($fixture) -ne $parent -or [IO.Path]::GetFileName($fixture) -notmatch '^terrasys-cold-kit-[a-f0-9]{32}$') { throw 'Unexpected kit fixture location.' }
  if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}
