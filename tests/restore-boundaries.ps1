# Exercise the replacement-host entry points against disposable files and a
# simulated offline engine. No Docker process or production data is accessed.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('terrasys-restore-boundaries-' + [guid]::NewGuid().ToString('N'))
$kit = Join-Path $fixture 'kit'
$payload = Join-Path $kit 'payload/TerraSys'
$destinationRoot = Join-Path $fixture 'target'
$restore = Join-Path $repo 'scripts/restore-offline-kit.ps1'
$events = [Collections.Generic.List[string]]::new()
$fakeVolumes = @{}
$script:mode = 'normal'
function Write-Fixture([string]$Relative,[string]$Text='fixture') {
  $path = Join-Path $payload $Relative
  New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
  [IO.File]::WriteAllText($path,$Text)
}
function Assert-Result([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
}
function Expect-Rejection([scriptblock]$Action,[string]$Pattern) {
  try { & $Action | Out-Null } catch { if ($_.Exception.Message -match $Pattern) { return }; throw }
  throw "Expected rejection matching $Pattern"
}
function New-KitManifest {
  $records = @(Get-ChildItem -LiteralPath $kit -Recurse -File -Force |
    Where-Object { $_.FullName -ne (Join-Path $kit 'manifest.json') } | ForEach-Object {
      @{ Path=$_.FullName.Substring($kit.Length+1).Replace('\','/');Bytes=$_.Length;SHA256=(Get-FileHash -LiteralPath $_.FullName).Hash }
    })
  [IO.File]::WriteAllText((Join-Path $kit 'manifest.json'), ($records | ConvertTo-Json -Depth 5))
}
function Start-Process { $events.Add('worker') }
function docker {
  $global:LASTEXITCODE = 0
  switch ($args[0]) {
    'info' { return }
    'load' { $events.Add('load');return }
    'ps' {
      if ($args -contains '--filter') { return }
      if ($fakeVolumes.ContainsKey('services_terrasys_postgis_data')) { return 'terrasys-postgis' }
      return
    }
    'image' {
      if ($args[1] -eq 'tag') {
        if ($args[2] -notmatch '^sha256:') { throw 'Tagging an unresolved image.' }
        return
      }
      if ($args[1] -ne 'inspect') { throw "Unexpected image command $args" }
      if ($args[-1] -notmatch '^sha256:') { $global:LASTEXITCODE=1;return }
      return $args[-1]
    }
    'volume' {
      if ($args[1] -eq 'ls') { return @($fakeVolumes.Keys) }
      if ($args[1] -eq 'create') {
        if ($args[2] -ne '--label') { throw 'Unlabelled recovery volume' }
        $fakeVolumes[$args[-1]] = ($args[3] -split '=')[1]
        return
      }
      if ($args[1] -eq 'inspect') {
        return (@{Labels=@{'terrasys.recovery'=$fakeVolumes[$args[-1]]}} | ConvertTo-Json -Depth 5)
      }
      throw "Unexpected volume operation $args"
    }
    'run' {
      if ($args -notcontains '--pull=never' -or $args -notcontains $pgId) { throw 'Index extraction did not use the loaded image ID.' }
      $events.Add('tar')
      return
    }
    'compose' {
      if ($args -contains 'config') {
        $conf = Get-Content -Raw -LiteralPath (Join-Path $destinationRoot 'services/docker-compose.override.yml') | ConvertFrom-Json
        $cfg = $conf.services
        $mapped = @{}
        foreach ($row in @(
          @('postgis','terrasys_postgis_data','services_terrasys_postgis_data','/var/lib/postgresql/data'),
          @('nominatim','terrasys_nominatim_data','services_terrasys_nominatim_data','/var/lib/postgresql/16/main'),
          @('osm-carto','terrasys_osm_carto_data','terrasys_osm_carto_data','/data/database/')
        )) {
          $mapped[$row[1]] = @{name=$row[2]}
          $cfg.($row[0]) | Add-Member -NotePropertyName volumes -NotePropertyValue @(@{type='volume';source=$row[1];target=$row[3]})
        }
        $cfg.api | Add-Member -NotePropertyName volumes -NotePropertyValue @(@{type='bind';source=(Join-Path $destinationRoot 'data/media');target='/data/media'})
        $cfg.valhalla | Add-Member -NotePropertyName volumes -NotePropertyValue @(@{type='bind';source=(Join-Path $destinationRoot 'products/routing/valhalla');target='/custom_files'})
        if ($mode -eq 'wrong-volume') { $mapped.terrasys_postgis_data.name = 'unexpected_postgis' }
        return (@{services=$cfg;volumes=$mapped} | ConvertTo-Json -Depth 8)
      }
      if ($args -contains 'ps' -or $args -contains 'stop') { return }
      if ($args -notcontains 'up' -or $args -notcontains '--no-build' -or $args -notcontains 'never') { throw "Unexpected Compose operation $args" }
      if ($args[-1] -eq 'postgis') {
        $events.Add('postgis')
        $override = Get-Content -Raw -LiteralPath (Join-Path $destinationRoot 'services/docker-compose.override.yml') | ConvertFrom-Json
        $fakeVolumes.services_terrasys_postgis_data = $override.volumes.terrasys_postgis_data.labels.'terrasys.recovery'
      } elseif ($args -contains '--no-deps') { $events.Add('dependencies') }
      else { $events.Add('publish') }
      return
    }
    'inspect' {
      if ($args -contains '--format') { throw 'Mount parsing must not depend on quoted command-line templates.' }
      if ($args[1] -eq 'terrasys-postgis') {
        $owner = if ($mode -eq 'other-owner') { 'foreign' } else { $fakeVolumes.services_terrasys_postgis_data }
        return (@{Config=@{Labels=@{'terrasys.recovery'=$owner}}; Image=$pgId; Mounts=@(@{Name='services_terrasys_postgis_data';Destination='/var/lib/postgresql/data'})} | ConvertTo-Json -Depth 5)
      }
      if ($args[1] -eq 'terrasys-nominatim') { return '[{"Mounts":[{"Name":"services_terrasys_nominatim_data","Destination":"/var/lib/postgresql/16/main"}]}]' }
      if ($args[1] -eq 'terrasys-valhalla') {
        return (@{Mounts=@(@{Source=(Join-Path $destinationRoot 'products/routing/valhalla');Destination='/custom_files'})} | ConvertTo-Json -Depth 5)
      }
      throw "Unexpected inspect $args"
    }
    'cp' {
      if ($args[1] -like 'terrasys-postgis:*') { [IO.File]::WriteAllBytes($args[-1],[byte[]]::new(2048)) }
      return
    }
    'exec' {
      if ($args -contains 'pg_restore') { $events.Add('pg_restore') }
      if ($args[-1] -like '*SELECT DISTINCT stored_path*') {
        $events.Add('media')
        return (@{files=@(@{stored_path='combined.jpg';byte_size=7;sha256=$photoHash})} | ConvertTo-Json -Depth 5)
      }
      if ($args[-1] -match '/route\?') {
        $events.Add('probe')
        if ($mode -eq 'probe-fail') { return '{}' }
        return '{"trip":{"legs":[{}]}}'
      }
      if ($args[-1] -match '/reverse\?') { return '{"display_name":"demo"}' }
      return
    }
    default { throw "Unexpected Docker invocation $args" }
  }
}
try {
  $contract = Get-Content -Raw -LiteralPath (Join-Path $repo 'config/offline-kit.json') | ConvertFrom-Json
  foreach ($name in $contract.requiredFiles) {
    $out = Join-Path $payload $name
    New-Item -ItemType Directory -Path (Split-Path -Parent $out) -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $repo $name) -Destination $out
  }
  Write-Fixture 'scripts/migrate-terrasys.ps1' '# fixture migration'
  Write-Fixture 'scripts/health-check.ps1' '$events.Add("health"); if ($mode -eq "unhealthy") { throw "Injected unhealthy service" }'
  Write-Fixture 'scripts/catalog-utils.ps1' 'function Get-TerraSysExpandedCatalog { param($Root) return @{datasets=@(@{id="demo";name="Demo";bounds=@(118,32,119,33)})} }'
  Write-Fixture 'backups/backup/terrasys.dump' ('x' * 2048)
  Write-Fixture 'backups/backup/media/combined.jpg'
  $dump = Join-Path $payload 'backups/backup/terrasys.dump'
  $photoHash = (Get-FileHash -LiteralPath (Join-Path $payload 'backups/backup/media/combined.jpg')).Hash
  Write-Fixture 'backups/backup/manifest.json' (@(
    @{Path='terrasys.dump';Bytes=2048;SHA256=(Get-FileHash -LiteralPath $dump).Hash}
    @{Path='media/combined.jpg';Bytes=7;SHA256=$photoHash}
  ) | ConvertTo-Json)
  $ids = @{}
  $refs = @()
  $i=0
  foreach ($item in $contract.images.PSObject.Properties) {
    $refs += [string]$item.Value
    $ids[$item.Value] = 'sha256:' + (++$i).ToString('x64')
  }
  $pgId = $ids[$contract.images.postgis]
  foreach ($path in @('raw/osm/china/terrasys-core-latest.osm.pbf','products/routing/valhalla/terrasys-core-latest.osm.pbf',
      'raw/osm/demo.pbf','products/encyclopedia/wikipedia_zh_all_mini_2026-05.zim','products/encyclopedia/wikivoyage_zh_all_maxi_2026-06.zim',
      'products/encyclopedia/encyclopedia.manifest.json','products/tiles/pmtiles/demo.pmtiles','products/elevation/N31/N31E120.hgt',
      '../../docker/nominatim-data.tar.gz','../../docker/osm-carto-data.tar.gz','../../docker/terrasys-images.tar')) {
    Write-Fixture $path
  }
  [IO.File]::WriteAllBytes((Join-Path $payload 'products/elevation/N31/N31E120.hgt'), [byte[]]::new(2884802))
  foreach ($name in @('valhalla_tiles.tar','valhalla.json','admins.sqlite','timezones.sqlite','default_speeds.json','file_hashes.txt')) {
    Write-Fixture "products/routing/valhalla/$name"
  }
  $hash = (Get-FileHash -LiteralPath (Join-Path $payload 'raw/osm/demo.pbf')).Hash
  Write-Fixture 'products/osm-carto/osm-carto.manifest.json' '{"source":{"file":"raw/osm/demo.pbf"}}'
  Write-Fixture 'products/tiles/pmtiles/demo.manifest.json' (@{source=@{sha256=$hash}} | ConvertTo-Json -Depth 5)
  Write-Fixture 'raw/osm/china/terrasys-core.manifest.json' (@{product=@{sha256=$hash};inputs=@(@{id='demo';sha256=$hash})} | ConvertTo-Json -Depth 5)
  Write-Fixture 'shared-index-snapshot.json' (@{
    schemaVersion=1;sourceSha256=$hash;archiveSha256=$hash;routingSha256=$hash
    probes=@(@{id='demo';sha256=$hash;lat=32.02;lon=118.15;endLat=32.04;endLon=118.16;name='Town'})
  } | ConvertTo-Json -Depth 5)
  $info = @{
    schemaVersion=6; databaseBackup='backup'; advancedCapabilities=$true; regionPacks=@(@{id='demo';source='raw/osm/demo.pbf'})
    nominatimIndexIncluded=$true; nominatimIndexArchive='docker/nominatim-data.tar.gz'
    osmCartoIncluded=$true; osmCartoArchive='docker/osm-carto-data.tar.gz'
    operationalResources=@(); includesDockerImages=$true; dockerImages=$refs; dockerImageIds=$ids
  }
  Write-Fixture '../../kit-info.json' ($info | ConvertTo-Json -Depth 6)
  New-KitManifest
  Write-Fixture 'services/.env' 'POSTGIS_VOLUME_NAME=old'
  Write-Fixture 'services/compose.override.yaml' 'unlisted'
  $script:mode = 'wrong-volume'
  Expect-Rejection { & $restore -KitDirectory $kit -TargetDirectory $destinationRoot } 'Unexpected target volume for postgis'
  Assert-Result (($events -join ',') -eq 'load') 'Touched a volume before configuration checks'
  Assert-Result (-not (Test-Path -LiteralPath (Join-Path $destinationRoot 'services/compose.override.yaml'))) 'Copied unlisted override'
  Assert-Result (-not (Select-String -LiteralPath (Join-Path $destinationRoot 'services/.env') -Pattern 'POSTGIS_VOLUME_NAME' -Quiet)) 'Copied a stale .env'
  $script:mode = 'probe-fail'
  Expect-Rejection { & $restore -KitDirectory $kit -TargetDirectory $destinationRoot -Resume } 'Route probe failed'
  Assert-Result (($events -join ',') -eq 'load,postgis,pg_restore,media,tar,tar,dependencies,probe') "Wrong publication order: $events"
  . (Join-Path $repo 'scripts/recovery-checks.ps1')
  Expect-Rejection { Assert-TerraSysRestoreComplete $destinationRoot } 'Resume'
  $script:mode = 'other-owner'
  Expect-Rejection { & $restore -KitDirectory $kit -TargetDirectory $destinationRoot -Resume } 'does not belong'
  $envFile = Join-Path $destinationRoot 'services/.env'
  $content = [IO.File]::ReadAllBytes($envFile)
  try {
    Add-Content -LiteralPath $envFile -Value 'POSTGIS_VOLUME_NAME=foreign'
    Expect-Rejection { & $restore -KitDirectory $kit -TargetDirectory $destinationRoot -Resume } 'environment changed'
  }
  finally { [IO.File]::WriteAllBytes($envFile,$content) }
  $helper = Join-Path $destinationRoot 'scripts/catalog-utils.ps1'
  $content = [IO.File]::ReadAllBytes($helper)
  try {
    Add-Content -LiteralPath $helper -Value '# changed helper'
    Expect-Rejection { & $restore -KitDirectory $kit -TargetDirectory $destinationRoot -Resume } 'file changed'
  }
  finally { [IO.File]::WriteAllBytes($helper,$content) }
  $script:mode = 'unhealthy'
  Expect-Rejection { & $restore -KitDirectory $kit -TargetDirectory $destinationRoot -Resume } 'Injected unhealthy service'
  Expect-Rejection { Assert-TerraSysRestoreComplete $destinationRoot } 'Resume'
  Assert-Result (-not ($events -contains 'worker')) 'Worker started before health checks passed.'
  $script:mode = 'normal'
  & $restore -KitDirectory $kit -TargetDirectory $destinationRoot -Resume
  $expected = 'load,postgis,pg_restore,media,tar,tar,dependencies,probe,' +
    'postgis,media,dependencies,probe,publish,health,postgis,media,dependencies,probe,publish,health,worker'
  Assert-Result (($events -join ',') -eq $expected) "Unexpected resume actions: $events"
  Assert-TerraSysRestoreComplete $destinationRoot
  $lock = Enter-TerraSysServiceStart $destinationRoot
  try { Expect-Rejection { Enter-TerraSysServiceStart $destinationRoot -ForRestore } 'lock|used|in use|another process|使用' }
  finally { $lock.Dispose() }

  # Recreate a v5 payload with no shared-index registration helper.
  foreach ($relative in @('services/.env','services/compose.override.yaml','shared-index-snapshot.json','scripts/shared-index-support.ps1')) {
    Move-Item -LiteralPath (Join-Path $payload $relative) -Destination (Join-Path $fixture ([IO.Path]::GetFileName($relative)))
  }
  $contract.requiredFiles = @($contract.requiredFiles | Where-Object { $_ -ne 'scripts/shared-index-support.ps1' })
  Write-Fixture 'config/offline-kit.json' ($contract | ConvertTo-Json -Depth 5)
  $info.schemaVersion = 5
  Write-Fixture '../../kit-info.json' ($info | ConvertTo-Json -Depth 6)
  New-KitManifest
  $legacy = Join-Path $fixture 'legacy'
  & $restore -KitDirectory $kit -TargetDirectory $legacy -PrepareOnly -SkipImageLoad
  Assert-Result (Test-Path -LiteralPath (Join-Path $legacy 'backups/backup/terrasys.dump')) 'Legacy extraction did not restore the dump.'
  Write-Host 'Recovery boundaries passed (host configuration, volumes, image identities, rollback gates, resume and legacy extraction).'
}
finally {
  $parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]@('\','/'))
  if ([IO.Path]::GetDirectoryName($fixture) -ne $parent -or [IO.Path]::GetFileName($fixture) -notmatch '^terrasys-restore-boundaries-[a-f0-9]{32}$') { throw 'Unexpected fixture root.' }
  if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}
