# Run the actual offline drill against mock services and a one-region snapshot.
# No Docker daemon, user files or network access are needed.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$fixture = Join-Path ([IO.Path]::GetTempPath()) ("terrasys-drill-" + [guid]::NewGuid().ToString('N'))
$scripts = Join-Path $fixture 'scripts'
$kitRoot = Join-Path $fixture 'offline-kit'
$kit = Join-Path $kitRoot '01-good'
$payload = Join-Path $kit 'payload/TerraSys'
$calls = [Collections.Generic.List[string]]::new()
function Write-DrillFile([string]$Path, [string]$Text) {
  New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
  [IO.File]::WriteAllText($Path, $Text)
}
function Assert-Drill([bool]$Valid, [string]$Message) { if (-not $Valid) { throw $Message } }
function Expect-DrillFailure([scriptblock]$Action, [string]$Message) {
  try { & $Action | Out-Null } catch { if ($_.Exception.Message -match $Message) { return }; throw }
  throw "Expected failure matching $Message"
}
function Write-DrillReceipt([string]$Directory, [int]$Version = 3, [bool]$Complete = $true) {
  $manifest = Join-Path $Directory 'manifest.json'
  Write-DrillFile $manifest '[]'
  Write-DrillFile (Join-Path $Directory 'kit-info.json') ($info | ConvertTo-Json -Depth 5)
  Write-DrillFile (Join-Path $Directory 'verification.json') (@{
    schemaVersion = $Version
    status = 'verified'
    projectComplete = $true
    rebuildReady = $Complete
    advancedReady = $true
    manifestSha256 = (Get-FileHash -LiteralPath $manifest).Hash
    capabilities = @('advanced','personal','images','rebuild-ready')
  } | ConvertTo-Json)
}

function docker {
  $global:LASTEXITCODE = 0
  $command = $args -join ' '
  if ($command -notlike '--context fixture *') { throw "Unexpected Docker context" }
  if ($args[2] -eq 'network' -and $args[3] -eq 'inspect') { return 'true' }
  if ($args[2] -eq 'run' -and ($args -contains 'tool-osmium' -or $args -contains 'tool-planetiler')) {
    Assert-Drill ($args -contains '--pull=never' -and $args -contains 'none') 'Build tool started without full offline isolation'
    $calls.Add($command)
    if ($toolMissing) { $global:LASTEXITCODE=1 }
    return
  }
  if ($args[2] -eq 'run' -and $args -contains '--urlRootLocation=/wiki') {
    $calls.Add($args[-2..-1] -join ' ')
  }
  if ($args[2] -ne 'exec') { return }
  $code = [string]$args[-1]
  if ($args -contains 'psql') {
    if ($code -like '*SELECT DISTINCT stored_path*') { return '{"files":[]}' }
    if ($code -like 'SELECT encode*') { return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("O'Brien Lake")) }
    return "0|0|0|$referenceCount|0|9"
  }
  if ($args -contains 'wget') {
    switch -Wildcard ($code) {
      '*/healthz' { return 'ok' }
      '*/api/health' { return '{"status":"ok"}' }
      '*/catalog' { return '{"tiles":{"places":{},"tracks":{}}}' }
      '*/wiki/catalog/*' { return '<name>wikipedia_zh_all</name><name>wikivoyage_zh_all</name>' }
      default { return }
    }
  }
  if ($args -notcontains 'python') { return }
  $calls.Add($code)
  switch -Wildcard ($code) {
    '*osm-carto/tile*' { return }
    '*/health*' { return '{"status":"ok","postgis":"fixture"}' }
    '*/status*' { return (@{status='ok';places=0;tracks=0;media=0;reference_places=$referenceCount} | ConvertTo-Json -Compress) }
    '*/map-packs*' { return '{"packs":[{"id":"alaska","installed":true,"sizeMatches":true,"url":"/tiles/alaska.pmtiles","manifestUrl":"/tiles/alaska.manifest.json"}]}' }
    '*/resources*' { return '{"cache":{"state":"cached"},"summary":{"mapPackCount":1},"updateChecks":[1,2,3,4,5,6,7,8]}' }
    '*/weather*' { return '{"type":"FeatureCollection","features":[{}]}' }
    '*/nautical*' { return '{"type":"FeatureCollection","features":[]}' }
    '*/capabilities*' { return '{"services":{"geocoder":{"available":true},"routing":{"available":true},"encyclopedia":{"available":true},"elevation":{"available":true}}}' }
    '*/reverse*' { return '{"name":"Local town","details":{"address":{"city":"Anchorage"}}}' }
    '*/geocode*' { return '{"results":[{}]}' }
    '*/elevation*' { return '{"elevation_m":0}' }
    '*/route*' {
      $encoded = ($code -split "'")[1]
      $request = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded)) | ConvertFrom-Json
      Assert-Drill ($request.locations[0].longitude -eq -149.9 -and $request.locations[1].latitude -eq 61.25) 'Wrong regional route sample'
      return '{"geometry":{"coordinates":[[1,2],[3,4]]},"profile":[{},{}]}'
    }
    '*/search*' {
      if ($info.advancedCapabilities -or $referenceCount) { return '{"results":[{}]}' }
      return '{"results":[]}'
    }
    '*/export/geojson*' { return '{"type":"FeatureCollection","features":0}' }
    '*/media*' { return '{"records":0,"firstFileBytesRead":0}' }
    '*socket*' { return }
    default { throw "Unexpected API request $code" }
  }
}

try {
  New-Item -ItemType Directory -Path $scripts -Force | Out-Null
  $drill = Join-Path $scripts 'test-offline-recovery.ps1'
  Copy-Item -LiteralPath (Join-Path $repo 'scripts/test-offline-recovery.ps1') -Destination $drill
  Copy-Item -LiteralPath (Join-Path $repo 'scripts/index-probes.ps1') -Destination $scripts
  Write-DrillFile (Join-Path $scripts 'catalog-utils.ps1') '# fixture'
  Write-DrillFile (Join-Path $scripts 'verify-offline-kit.ps1') 'param($KitDirectory,[switch]$NoReceipt) @{ProjectComplete=$true;RebuildReady=$true;AdvancedReady=$true;ElevationProbe=@{lon=-149.9;lat=61.9}}'
  Copy-Item -LiteralPath (Join-Path $repo 'scripts/recovery-checks.ps1') -Destination $scripts
  Write-DrillFile (Join-Path $scripts 'recovery-images.ps1') @'
function Initialize-TerraSysRecoveryImages { return @{postgis='pg';api='api';martin='martin';nginx='web';kiwix='wiki';valhalla='route';nominatim='nom';osmCarto='carto';osmium='tool-osmium';planetiler='tool-planetiler'} }
function Assert-TerraSysRecoveryContainer {}
'@
  Write-DrillFile (Join-Path $scripts 'shared-index-support.ps1') @'
. (Join-Path $PSScriptRoot 'index-probes.ps1')
function Register-TerraSysSharedIndexes {
  param($Root,$Maintenance,$Routing,$Nominatim,$Valhalla,$Volume,$ContextArgs)
  Write-DrillFile (Join-Path $Maintenance 'shared-index-state.json') '{"probes":[{"id":"alaska","lon":-149.9,"lat":61.2,"endLon":-149.8,"endLat":61.25,"name":"Anchorage"}]}'
}
'@
  $referenceCount = 0
  $info = @{
    id='one-region'; regionPacks=@(@{id='alaska'}); databaseBackup='fixture'; advancedCapabilities=$true
    nominatimIndexIncluded=$true; osmCartoIncluded=$true; nominatimIndexArchive='docker/nom.tar.gz'; osmCartoArchive='docker/carto.tar.gz'
  }
  Write-DrillReceipt $kit
  Write-DrillReceipt (Join-Path $kitRoot '02-obsolete') 2
  Write-DrillReceipt (Join-Path $kitRoot '03-data-only') 3 $false
  Write-DrillReceipt (Join-Path $kitRoot '04-stale')
  Write-DrillFile (Join-Path $kitRoot '04-stale/manifest.json') '[{}]'
  Write-DrillFile (Join-Path $kitRoot '05-broken/verification.json') 'partial'
  Write-DrillFile (Join-Path $payload 'backups/fixture/terrasys.dump') 'dummy'
  $countsPath = Join-Path $payload 'backups/fixture/counts.json'
  Write-DrillFile $countsPath '{"places":0,"tracks":0,"media":0,"collections":0,"referencePlaces":0}'
  Write-DrillFile (Join-Path $payload 'products/tiles/pmtiles/alaska.pmtiles') 'PMTiles'
  Write-DrillFile (Join-Path $payload 'products/tiles/pmtiles/alaska.details.pmtiles') 'PMTiles'
  Write-DrillFile (Join-Path $payload 'products/tiles/pmtiles/alaska.manifest.json') '{"details":{"file":"alaska.details.pmtiles"}}'
  $nauticalPath = Join-Path $payload 'products/nautical/nautical.manifest.json'
  Write-DrillFile $nauticalPath '{"features":0}'
  Write-DrillFile (Join-Path $payload 'products/weather/weather.manifest.json') '{"locations":1}'
  foreach ($file in @('wikipedia_zh_all_mini_2026-05.zim','wikivoyage_zh_all_maxi_2026-06.zim','wikipedia_zh_all_mini_2025-01.zim')) {
    Write-DrillFile (Join-Path $payload "products/encyclopedia/$file") 'archive'
  }
  foreach ($file in @('terrasys-core-latest.osm.pbf','valhalla_tiles.tar','valhalla.json','file_hashes.txt','admins.sqlite','timezones.sqlite','default_speeds.json')) {
    Write-DrillFile (Join-Path $payload "products/routing/valhalla/$file") 'route'
  }
  $gridPath = Join-Path $payload 'products/elevation/N61/N61W150.hgt'
  Write-DrillFile $gridPath ''
  [IO.File]::WriteAllBytes($gridPath, (New-Object byte[] (1201 * 1201 * 2)))

  $toolMissing = $true
  Expect-DrillFailure { & $drill -RecoveryContext fixture } 'Starting the archived Osmium tool'
  $toolMissing = $false
  & $drill -RecoveryContext fixture | Out-Null
  $audit = Get-ChildItem -LiteralPath (Join-Path $fixture 'runtime/recovery-audit') -Filter '*.json' | Where-Object { (Get-Content -Raw -LiteralPath $_.FullName | ConvertFrom-Json).success } | Select-Object -First 1
  $report = Get-Content -Raw -LiteralPath $audit.FullName | ConvertFrom-Json
  Assert-Drill ($report.buildToolsVerified -and ($calls -match 'tool-planetiler')) 'Offline build dependencies were not started'
  Assert-Drill ($report.success -and $report.kit -eq $kit) 'Did not select the verified current full kit'
  Assert-Drill ($report.checks.regionPacks -eq 1 -and $report.checks.exportFeatures -eq 0 -and $report.checks.nauticalFeatures -eq 0) 'Valid single-pack or empty counts rejected'
  Assert-Drill ([bool]($calls -match 'osm-carto/tile/8/21/72.png')) 'Carto did not use the local probe'
  Assert-Drill ([bool]($calls -match '/elevation\?longitude=-149.9&latitude=61.9')) 'Elevation probe did not use the archived HGT'
  Assert-Drill ([bool]($calls -match '/search\?q=Local%20town')) 'Search did not use the reverse result'
  Assert-Drill ([bool]($calls -match '^wikipedia_zh_all_mini_2026-05.zim wikivoyage_zh_all_maxi_2026-06.zim$')) 'Kiwix did not use runtime archives'
  Write-DrillFile $countsPath '{"places":0,"tracks":1,"media":0,"collections":0,"referencePlaces":0}'
  Expect-DrillFailure { & $drill -RecoveryContext fixture } 'tracks count differs'
  Remove-Item -LiteralPath $countsPath
  $info.advancedCapabilities = $false
  Write-DrillReceipt $kit
  & $drill -KitDirectory $kit -RecoveryContext fixture -DataOnly | Out-Null
  Assert-Drill ([bool]($calls -match '/search\?q=terrasys')) 'Base-only empty database search was not exercised'
  $referenceCount = 1
  & $drill -KitDirectory $kit -RecoveryContext fixture -DataOnly | Out-Null
  Assert-Drill ([bool]($calls -match "^http://127.0.0.1:8000/search\?q=O(%27|')Brien%20Lake")) 'Search did not use restored reference data as a separate URL argument'
  Write-DrillFile $nauticalPath '{"features":1}'
  Expect-DrillFailure { & $drill -RecoveryContext fixture } 'overlay does not match'
  Write-DrillFile $nauticalPath '{"features":0}'
  $info.regionPacks = @(@{id='alaska'},@{id='missing'})
  Write-DrillReceipt $kit
  Expect-DrillFailure { & $drill -RecoveryContext fixture } 'Missing archived region'
  Write-Host 'Snapshot-driven offline drill tests passed.'
}
finally {
  $resolved = [IO.Path]::GetFullPath($fixture)
  $parent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]@('\','/'))
  if ([IO.Path]::GetDirectoryName($resolved) -ne $parent -or [IO.Path]::GetFileName($resolved) -notmatch '^terrasys-drill-[a-f0-9]{32}$') { throw 'Unexpected fixture root' }
  if (Test-Path -LiteralPath $resolved) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
