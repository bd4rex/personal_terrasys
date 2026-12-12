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
foreach($name in @($contract.requiredFiles)+@($contract.rootFiles)+@('scripts/create-offline-kit.ps1','scripts/prune-offline-kits.ps1','docs/OFFLINE_RECOVERY.md','scripts/refresh-offline-kit.ps1')) {
  $dest=Join-Path $fixture $name
  New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
  Copy-Item -LiteralPath (Join-Path $repo $name) -Destination $dest -Force
}
Write-KitFixture 'scripts/catalog-utils.ps1' 'function Get-TerraSysExpandedCatalog { param($Root) return [pscustomobject]@{datasets=@([pscustomobject]@{id="demo";url="/tiles/demo.pmtiles";manifestUrl="/tiles/demo.manifest.json";bounds=@(118,32,119,33)})} }'
Write-KitFixture 'scripts/backup-terrasys.ps1' 'param([switch]$PassThru) Get-Item -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) "backups/fake")'
Write-KitFixture 'backups/fake/terrasys.dump' ('F'*2048)
Write-KitFixture 'backups/fake/manifest.json' (@{Path='terrasys.dump';Bytes=2048;SHA256=(Get-FileHash -LiteralPath (Join-Path $fixture 'backups/fake/terrasys.dump')).Hash}|ConvertTo-Json)
foreach($file in @('raw/osm/china/china-latest.osm.pbf','raw/osm/china/china.state.txt','raw/osm/polygons/test.poly','raw/planetiler-sources/manifest.json','raw/natural-earth/data','raw/osm/carto/base.pbf','products/nautical/seamarks.geojson','products/nautical/nautical.manifest.json','products/weather/latest.geojson','products/weather/weather.manifest.json','products/encyclopedia/encyclopedia.manifest.json','products/encyclopedia/travel-guide.manifest.json','products/encyclopedia/wikipedia_zh_all_mini_2026-05.zim','products/encyclopedia/wikivoyage_zh_all_maxi_2026-06.zim','raw/osm/china/terrasys-core-latest.osm.pbf','web/assets/overview/overview.manifest.json','products/elevation/N31/N31E120.hgt')) {
 Write-KitFixture $file
}
Write-KitFixture 'products/osm-carto/osm-carto.manifest.json' '{"source":{"file":"raw/osm/carto/base.pbf"}}'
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
$routing=Join-Path $fixture 'products/routing/valhalla'
Write-KitFixture 'raw/osm/china/terrasys-core.manifest.json' (@{inputs=$inputs;product=@{sha256=$coreHash}} | ConvertTo-Json -Depth 5)
Write-KitFixture 'data/maintenance/shared-index-state.json' (@{
  strategy='blue-green';status='active';active=@{nominatimVolume='nom-data';valhallaPath=$routing}
  lastBuildMapAvailable=$true;inputs=$inputs;sourceSha256=$coreHash
} | ConvertTo-Json -Depth 5)
Write-KitFixture 'data/maintenance/map-pack-state.json' '{"disabledPackIds":[]}'
foreach($file in @('terrasys-core-latest.osm.pbf','valhalla_tiles.tar','valhalla.json','admins.sqlite','timezones.sqlite','default_speeds.json','file_hashes.txt')){Write-KitFixture "products/routing/valhalla/$file"}
$invocations=[Collections.Generic.List[string]]::new()
function docker {
  $global:LASTEXITCODE=0
  $invocations.Add(($args[0..1] -join ' '))
  switch ($args[0]) {
    'exec' {return}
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
      $backupBind=$args | Where-Object {$_ -like '*:/backup'}
      $folder=$backupBind.Substring(0,$backupBind.Length-8)
      $archiveName=[IO.Path]::GetFileName($args[-2])
      if (-not $folder.StartsWith($kitRoot + [IO.Path]::DirectorySeparatorChar)){ throw 'Unexpected archive path' }
      [IO.File]::WriteAllText((Join-Path $folder $archiveName),'fake-volume')
      return
    }
    'image' {return 'sha256:'+ ('d'*64)}
    'save' {if (-not $args[2].StartsWith($kitRoot + [IO.Path]::DirectorySeparatorChar)){throw 'Unexpected image path'};[IO.File]::WriteAllText($args[2],'fake-image');return}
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
$destination=Join-Path $fixture 'restored'
& $restore -KitDirectory $old -TargetDirectory $destination -SkipImageLoad -PrepareOnly | Out-Null
if (-not $oldResult.RebuildReady -or -not (Test-Path -LiteralPath (Join-Path $destination 'data/maintenance/validate-shared-index.json')) -or
    (Test-Path -LiteralPath (Join-Path $destination 'data/maintenance/shared-index-state.json'))) { throw 'Target validation was skipped or source pointers leaked.' }
$evidence=Join-Path $old 'payload/TerraSys/shared-index-snapshot.json'
$originalHash=(Get-FileHash -LiteralPath $evidence).Hash
Write-KitFixture 'data/maintenance/map-pack-state.json' '{"disabledPackIds":["demo"]}'
& (Join-Path $fixture 'scripts/refresh-offline-kit.ps1') -KitDirectory $old -SkipDockerImages | Out-Null
if ((Get-FileHash -LiteralPath $evidence).Hash -ne $originalHash -or
    (Get-Content -Raw -LiteralPath (Join-Path $old 'payload/TerraSys/data/maintenance/map-pack-state.json')) -match 'demo') {
  throw 'Refresh mixed old index archives with new source state.'
}
Write-KitFixture 'data/maintenance/map-pack-state.json' '{"disabledPackIds":[]}'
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
$fixtureStamp='20261212-000004'
$failStop=$false
& $create | Out-Null
if ((Test-Path -LiteralPath $old) -or (Test-Path -LiteralPath $partial)) { throw 'Equivalent replacement did not allow normal retention.' }
Write-Host 'Advanced offline-kit snapshot, recovery evidence, refresh and retention tests passed.'
}
finally {
  $parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]@('\','/'))
  if ([IO.Path]::GetDirectoryName($fixture) -ne $parent -or [IO.Path]::GetFileName($fixture) -notmatch '^terrasys-cold-kit-[a-f0-9]{32}$') { throw 'Unexpected kit fixture location.' }
  if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}
