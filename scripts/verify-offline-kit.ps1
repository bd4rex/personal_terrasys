param(
  [Parameter(Mandatory = $true)]
  [string]$KitDirectory,
  [switch]$NoReceipt
)

$ErrorActionPreference = "Stop"
$kit = (Resolve-Path -LiteralPath $KitDirectory).Path.TrimEnd('\')
$manifestPath = Join-Path $kit "manifest.json"
if (-not (Test-Path -LiteralPath $manifestPath)) {
  throw "Offline-kit manifest is missing: $manifestPath"
}

$parsedManifest = Get-Content -Encoding UTF8 -Raw -LiteralPath $manifestPath | ConvertFrom-Json
$entries = @($parsedManifest)
if ($entries.Count -lt 1) { throw "Offline-kit manifest is empty." }
$verificationPath = Join-Path $kit "verification.json"
if (-not $NoReceipt -and (Test-Path -LiteralPath $verificationPath)) {
  Remove-Item -LiteralPath $verificationPath -Force
}
$kitInfoPath = Join-Path $kit "kit-info.json"
if (-not (Test-Path -LiteralPath $kitInfoPath -PathType Leaf)) { throw "Offline-kit metadata is missing." }
$kitInfo = Get-Content -Encoding UTF8 -Raw -LiteralPath $kitInfoPath | ConvertFrom-Json

$verifiedBytes = [int64]0
$byPath = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
foreach ($entry in $entries) {
  $relative = ([string]$entry.Path).Replace('\', '/')
  if ($relative -match '^payload/TerraSys/(?:services/)?(?:\.env|(?:docker-)?compose\.override\.ya?ml)$') {
    throw "Host configuration must not be included in an offline kit: $relative"
  }
  if ($relative -match '^payload/TerraSys/data/restore-recovery/') { throw "Unexpected recovery state in kit: $relative" }
  $segments = @($relative.Split('/'))
  if ([IO.Path]::IsPathRooted($relative) -or $relative.Contains(':') -or
      $segments.Count -lt 1 -or $segments -contains '..' -or $segments -contains '.' -or
      $segments -contains '') {
    throw "Unsafe path in offline-kit manifest: $relative"
  }
  # Avoid GetFullPath here: deeply nested browser assets can exceed legacy MAX_PATH.
  $candidate = Join-Path $kit $relative.Replace('/', '\')
  if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
    throw "Offline-kit file is missing: $relative"
  }
  $byPath.Add($relative, $entry)
  $file = Get-Item -LiteralPath $candidate -Force
  if ($file.Length -ne [int64]$entry.Bytes) {
    throw "Offline-kit size mismatch: $relative"
  }
  $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $candidate).Hash.ToLowerInvariant()
  if ($hash -ne ([string]$entry.SHA256).ToLowerInvariant()) {
    throw "Offline-kit checksum mismatch: $relative"
  }
  $verifiedBytes += $file.Length
}

# The kit-root copy of this verifier is standalone. Read only checksum-covered
# data, never dot-source a helper supplied by the archive.
function Read-VerifiedJson([string]$Path) {
  if (-not $byPath.ContainsKey($Path)) { throw "Missing archived metadata: $Path" }
  return Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $kit $Path) | ConvertFrom-Json
}

function Get-ArchivedElevationProbe([object[]]$Grids) {
  # Use exactly the same non-void point for verification and the API drill.
  # A single valid sample suffices because retained ocean tiles can be all void.
  foreach ($grid in $Grids) {
    if ([IO.Path]::GetFileName($grid.Path) -cnotmatch '^([NS])(\d{2})([EW])(\d{3})\.hgt$' -or
        [int64]$grid.Bytes -notin @(2884802,25934402)) { continue }
    $lat = [int]$Matches[2]
    $lon = [int]$Matches[4]
    if ($Matches[1] -eq 'S') { $lat = -$lat }
    if ($Matches[3] -eq 'W') { $lon = -$lon }
    if ($lat -lt -90 -or $lat -ge 90 -or $lon -lt -180 -or $lon -ge 180) { continue }
    $size = [int][math]::Sqrt($grid.Bytes/2)
    $step = [int](($size-1)/10)
    $stream = [IO.File]::OpenRead((Join-Path $kit $grid.Path))
    try {
      for ($row=$step; $row -lt $size-1; $row+=$step) {
        for ($col=$step; $col -lt $size-1; $col+=$step) {
          $stream.Position = 2*($row*$size+$col)
          $high = $stream.ReadByte()
          $low = $stream.ReadByte()
          if ($high -lt 0 -or $low -lt 0) { throw "Elevation grid changed during verification: $($grid.Path)" }
          if ($high -eq 128 -and $low -eq 0) { continue }
          return @{lon=$lon+$col/($size-1);lat=$lat+1-$row/($size-1)}
        }
      }
    } finally { $stream.Dispose() }
  }
}

function Get-ArchivedMapSources {
  $base = 'payload/TerraSys/web/config/'
  $catalog = Read-VerifiedJson ($base+'map-catalog.json')
  $regional = Read-VerifiedJson ($base+'region-catalog.json')
  $world = Read-VerifiedJson ($base+'world-region-catalog.json')
  if ($catalog.datasets) { throw 'Invalid archived base map catalog.' }
  $byId = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
  foreach ($item in $world.datasets) { $byId.Add([string]$item.id, $item) }
  $overrides = $base+'world-region-source-overrides.json'
  if ($byPath.ContainsKey($overrides)) {
    $patches = Read-VerifiedJson $overrides
    if ($patches.schemaVersion -ne 1 -or -not $patches.datasets) { throw 'Invalid archived map overrides.' }
    foreach ($item in $patches.datasets.PSObject.Properties) {
      if (-not $byId.ContainsKey($item.Name)) { throw "Unknown archived map override: $($item.Name)" }
      foreach ($field in $item.Value.PSObject.Properties) {
        $byId[$item.Name] | Add-Member -NotePropertyName $field.Name -NotePropertyValue $field.Value -Force
      }
    }
  }
  foreach ($unit in $regional.datasets) {
    $byId.Add([string]$unit.id, [pscustomobject]@{
      id=$unit.id; bounds=$unit.bounds
      url=$regional.defaults.urlTemplate.Replace('{id}', $unit.id)
      manifestUrl=$regional.defaults.manifestUrlTemplate.Replace('{id}', $unit.id)
    })
  }
  $disabled = @()
  $preferences = 'payload/TerraSys/data/maintenance/map-pack-state.json'
  if ($byPath.ContainsKey($preferences)) { $disabled = @((Read-VerifiedJson $preferences).disabledPackIds) }
  $sources = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
  foreach ($pack in $kitInfo.regionPacks) {
    $id = [string]$pack.id
    $entry = $byId[$id]
    $product = "products/tiles/pmtiles/$id.pmtiles"
    $inputPath = "payload/TerraSys/$($pack.source)"
    if (-not $entry -or $entry.id -cne $id -or @($entry.bounds).Count -ne 4 -or
        $entry.url -cne "/tiles/$id.pmtiles" -or $entry.manifestUrl -cne "/tiles/$id.manifest.json" -or
        ($pack.PSObject.Properties['product'] -and $pack.product -cne $product) -or
        -not $byPath.ContainsKey("payload/TerraSys/$product") -or -not $byPath.ContainsKey($inputPath)) {
      throw "Map catalog or files do not match archived region: $id"
    }
    $map = Read-VerifiedJson "payload/TerraSys/products/tiles/pmtiles/$id.manifest.json"
    if ($map.source.sha256 -ne $byPath[$inputPath].SHA256 -or
        ([string]$map.source.file).Replace('\','/') -cne $pack.source) { throw "Map source mismatch: $id" }
    $details = ([string]$map.details.file).Replace('\','/')
    if (-not $details.StartsWith("products/tiles/pmtiles/$id.details.", [StringComparison]::Ordinal) -or
        $details -cne [string]$pack.details -or -not $details.EndsWith('.pmtiles')) {
      throw "Map detail path mismatch: $id"
    }
    foreach ($asset in @(@{file=$product;metadata=$map.product},@{file=$details;metadata=$map.details})) {
      $archived = $byPath["payload/TerraSys/$($asset.file)"]
      if (-not $archived -or [int64]$archived.Bytes -lt 7 -or [int64]$archived.Bytes -ne [int64]$asset.metadata.bytes -or
          $archived.SHA256 -ne $asset.metadata.sha256) { throw "Inconsistent archived map data: $($asset.file)" }
    }
    if ($id -notin $disabled) { $sources.Add($id, [string]$map.source.sha256) }
  }
  return $sources
}

function Test-ArchivedIndexInputs([object[]]$Items) {
  if (-not $enabledSources.Count -or $Items.Count -ne $enabledSources.Count) { return $false }
  $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($item in $Items) {
    $id = [string]$item.id
    if (-not $seen.Add($id) -or -not $enabledSources.ContainsKey($id) -or
        $item.sha256 -ne $enabledSources[$id]) { return $false }
  }
  return $true
}

$projectComplete = $false
$imagesComplete = $false
$backupName = if ($kitInfo.PSObject.Properties['databaseBackup']) { [string]$kitInfo.databaseBackup } else { '' }
if ([int]$kitInfo.schemaVersion -ge 5 -or $backupName) {
  if (-not $byPath.ContainsKey('kit-info.json') -or $backupName -notmatch '^[a-zA-Z0-9_-][a-zA-Z0-9_.-]*$') {
    throw "Offline kit lacks a valid, checksum-covered databaseBackup selection."
  }
  $backupPrefix = "payload/TerraSys/backups/$backupName/"
  $innerPath = $backupPrefix + 'manifest.json'
  if (-not $byPath.ContainsKey($innerPath)) { throw "Personal backup manifest is missing: $innerPath" }
  $inner = Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $kit $innerPath) | ConvertFrom-Json
  $innerPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($file in $inner) {
    $relative = ([string]$file.Path).Replace('\', '/')
    $full = $backupPrefix + $relative
    # Every outer entry has already passed path, size and hash checks.
    if (-not $innerPaths.Add($relative) -or -not $byPath.ContainsKey($full) -or
        [int64]$file.Bytes -ne [int64]$byPath[$full].Bytes -or $file.SHA256 -ne $byPath[$full].SHA256) {
      throw "Personal backup entry is missing or inconsistent: $full"
    }
  }
  $dumpName = if (Test-Path -LiteralPath (Join-Path $kit ($backupPrefix + 'terrasys.dump'))) { 'terrasys.dump' } else { 'personal_gis.dump' }
  if (-not $innerPaths.Contains($dumpName) -or [int64]$byPath[$backupPrefix + $dumpName].Bytes -le 0) {
    throw "Personal database dump is missing from the selected backup."
  }
  foreach ($entryPath in $byPath.Keys) {
    if ($entryPath.StartsWith($backupPrefix + 'media/', [StringComparison]::Ordinal) -and
        -not $innerPaths.Contains($entryPath.Substring($backupPrefix.Length))) {
      throw "Media is not protected by the personal backup manifest: $entryPath"
    }
  }
}
$includesDockerImages = $kitInfo.PSObject.Properties['includesDockerImages'] -and [bool]$kitInfo.includesDockerImages
if ([int]$kitInfo.schemaVersion -ge 5) {
  $contractEntry = "payload/TerraSys/config/offline-kit.json"
  if (-not ($entries.Path -contains $contractEntry)) { throw "Offline-kit build contract is missing: $contractEntry" }
  $contract = Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $kit $contractEntry) | ConvertFrom-Json
  if ([int]$contract.schemaVersion -ne 1 -or @($contract.requiredFiles).Count -lt 1 -or
      -not $contract.PSObject.Properties['images'] -or @($contract.images.PSObject.Properties).Count -lt 1) {
    throw "Offline-kit build contract is invalid."
  }
  foreach ($relative in $contract.requiredFiles) {
    $requiredEntry = "payload/TerraSys/$relative"
    if (-not ($entries.Path -contains $requiredEntry)) { throw "Rebuild-ready offline-kit payload is incomplete: $requiredEntry" }
  }
  # Older contracts do not require the files used by the new recovery path.
  # Keep extraction possible, but never use such a kit to displace a complete one.
  $projectComplete = $true
  foreach ($helper in @('recovery-checks','recovery-images','shared-index-support','index-probes','index-candidate',
      'carto-switch','start-terrasys','restore-terrasys','map-version-utils','health-check','migrate-terrasys','catalog-utils')) {
    if (-not $byPath.ContainsKey("payload/TerraSys/scripts/$helper.ps1")) { $projectComplete = $false }
  }
  foreach ($startup in @('start-terrasys','restore-terrasys')) {
    $scriptName = "payload/TerraSys/scripts/$startup.ps1"
    if (-not $byPath.ContainsKey($scriptName) -or
        -not (Select-String -LiteralPath (Join-Path $kit $scriptName) -SimpleMatch '$RecoveryLease' -Quiet) -or
        ($startup -eq 'start-terrasys' -and -not (Select-String -LiteralPath (Join-Path $kit $scriptName) -SimpleMatch '$RecoveryFiles' -Quiet))) {
      $projectComplete = $false
    }
  }
  if ($includesDockerImages) {
    $inventory = if ($kitInfo.PSObject.Properties['dockerImages']) { @($kitInfo.dockerImages) } else { @() }
    # Keep the top-level verifier standalone; do not execute scripts from the kit payload.
    foreach ($property in $contract.images.PSObject.Properties) {
      $required = [string]$property.Value
      $digest = if ($required -match '@(sha256:[a-fA-F0-9]{64})$') { $Matches[1] } else { $null }
      $found = $false
      foreach ($image in $inventory) {
        $candidate = ([string]$image).Trim()
        if ($candidate.Equals($required, [StringComparison]::Ordinal) -or
            ($digest -and ($candidate.Equals($digest, [StringComparison]::OrdinalIgnoreCase) -or
              $candidate.EndsWith("@$digest", [StringComparison]::OrdinalIgnoreCase)))) {
          $found = $true
          break
        }
      }
      if (-not $found) { throw "Offline-kit Docker image inventory is incomplete: $required" }
      if ($kitInfo.PSObject.Properties['dockerImageIds'] -and $kitInfo.dockerImageIds) {
        $identity = $kitInfo.dockerImageIds.PSObject.Properties[$candidate]
        if (-not $identity -or $identity.Value -notmatch '^sha256:[a-f0-9]{64}$') {
          throw "Offline-kit Docker image ID is missing or invalid: $candidate"
        }
      }
    }
    $imagesComplete = [int]$kitInfo.schemaVersion -lt 6 -or
      ($kitInfo.PSObject.Properties['dockerImageIds'] -and $kitInfo.dockerImageIds)
  }
}
else {
  Write-Warning "Legacy offline kit: existing files are verified, but Linux entry points and rebuild inputs are not guaranteed. Refresh the kit to validate rebuild completeness."
}
if ($includesDockerImages -and (-not $byPath.ContainsKey("docker/terrasys-images.tar") -or [int64]$byPath["docker/terrasys-images.tar"].Bytes -le 0)) {
  throw "Offline-kit metadata references a missing Docker image archive."
}
$rebuildReady = $projectComplete -and $imagesComplete
$advancedReady = $false
$elevationProbe = $null
$enabledSources = @{}
if ([int]$kitInfo.schemaVersion -ge 6 -and $kitInfo.regionPacks) {
  try { $enabledSources = Get-ArchivedMapSources }
  catch {
    Write-Warning "Map snapshot cannot be restored as a project. $($_.Exception.Message)"
    $projectComplete = $false
    $rebuildReady = $false
  }
}

if ($kitInfo.advancedCapabilities) {
  foreach ($relative in @(
    "payload/TerraSys/raw/osm/china/terrasys-core-latest.osm.pbf",
    "payload/TerraSys/raw/osm/china/terrasys-core.manifest.json",
    "payload/TerraSys/products/routing/valhalla/valhalla_tiles.tar",
    "payload/TerraSys/products/encyclopedia/encyclopedia.manifest.json"
  )) {
    if (-not ($entries.Path -contains $relative)) { throw "Advanced offline-kit payload is incomplete: $relative" }
  }
}
if ($kitInfo.PSObject.Properties['operationalResources'] -and @($kitInfo.operationalResources).Count) {
  foreach ($relative in @(
    "payload/TerraSys/web/assets/overview/overview.manifest.json",
    "payload/TerraSys/products/weather/latest.geojson",
    "payload/TerraSys/products/weather/weather.manifest.json",
    "payload/TerraSys/products/nautical/seamarks.geojson",
    "payload/TerraSys/products/nautical/nautical.manifest.json",
    "payload/TerraSys/products/encyclopedia/travel-guide.manifest.json"
  )) {
    if (-not $byPath.ContainsKey($relative) -or [int64]$byPath[$relative].Bytes -le 0) { throw "Operational offline-kit payload is incomplete: $relative" }
  }
  if ([int]$kitInfo.schemaVersion -ge 6) {
    foreach ($overlay in @(
      @('weather/weather.manifest.json','weather/latest.geojson','locations'),
      @('nautical/nautical.manifest.json','nautical/seamarks.geojson','features')
    )) {
      $base = 'payload/TerraSys/products/'
      $metadata = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $kit ($base+$overlay[0])) | ConvertFrom-Json
      $entry = $byPath[$base+$overlay[1]]
      $field = $overlay[2]
      if ($metadata.sha256 -ne $entry.SHA256 -or [int64]$metadata.bytes -ne [int64]$entry.Bytes -or
          $null -eq $metadata.$field -or [int64]$metadata.$field -lt 0 -or
          ($field -eq 'locations' -and [int64]$metadata.$field -eq 0)) {
        throw "Offline overlay does not match its manifest: $($overlay[1])"
      }
    }
  }
  foreach ($relative in @('products/encyclopedia/wikipedia_zh_all_mini_2026-05.zim',
      'products/encyclopedia/wikivoyage_zh_all_maxi_2026-06.zim',
      'web/assets/overview/gray-earth.jpg','web/assets/overview/world-overview.pmtiles')) {
    $file = "payload/TerraSys/$relative"
    $minimum = switch ($relative) { 'web/assets/overview/gray-earth.jpg' { 1048576 } 'web/assets/overview/world-overview.pmtiles' { 127 } default { 1 } }
    if ([int]$kitInfo.schemaVersion -ge 6 -and (-not $byPath.ContainsKey($file) -or [int64]$byPath[$file].Bytes -lt $minimum)) {
      throw "Operational offline-kit content is missing or incomplete: $file"
    }
  }
}
$zimReady = $false
if ([int]$kitInfo.schemaVersion -ge 6 -and ($kitInfo.advancedCapabilities -or $kitInfo.operationalResources)) {
  $zimReady = $true
  foreach ($pair in @(@('encyclopedia','wikipedia_zh_all_mini_2026-05.zim'),@('travel-guide','wikivoyage_zh_all_maxi_2026-06.zim'))) {
    $relative = 'products/encyclopedia/' + $pair[1]
    $file = "payload/TerraSys/$relative"
    try {
      $declaration = Read-VerifiedJson "payload/TerraSys/products/encyclopedia/$($pair[0]).manifest.json"
      if (-not $byPath.ContainsKey($file) -or $declaration.file -cne $relative -or
          [int64]$declaration.bytes -le 0 -or [int64]$declaration.bytes -ne [int64]$byPath[$file].Bytes -or
          $declaration.sha256 -ne $byPath[$file].SHA256) { throw 'Archive does not match its original download manifest.' }
    }
    catch {
      Write-Warning "Cannot verify $relative. $($_.Exception.Message)"
      $zimReady = $false
      $rebuildReady = $false
    }
  }
}
$hasEvidence = $byPath.ContainsKey('payload/TerraSys/shared-index-snapshot.json')
if ($kitInfo.advancedCapabilities -and $kitInfo.nominatimIndexIncluded) {
  $corePath = 'payload/TerraSys/raw/osm/china/terrasys-core.manifest.json'
  $core = Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $kit $corePath) | ConvertFrom-Json
  $sourceDigest = [string]$core.product.sha256
  foreach ($name in @('raw/osm/china/terrasys-core-latest.osm.pbf', 'products/routing/valhalla/terrasys-core-latest.osm.pbf')) {
    if ($sourceDigest -notmatch '^[a-f0-9]{64}$' -or -not $byPath.ContainsKey("payload/TerraSys/$name") -or
        [int64]$byPath["payload/TerraSys/$name"].Bytes -le 0 -or
        $byPath["payload/TerraSys/$name"].SHA256 -ne $sourceDigest) { throw "Shared index source mismatch: $name" }
  }
  if ([int]$kitInfo.schemaVersion -ge 6) {
    if ($projectComplete -and -not (Test-ArchivedIndexInputs $core.inputs)) {
      throw 'Shared index inputs differ from the archived maps.'
    }
  }
  if ($hasEvidence) {
    $evidence = Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $kit 'payload/TerraSys/shared-index-snapshot.json') | ConvertFrom-Json
    if ($evidence.schemaVersion -ne 1 -or $evidence.sourceSha256 -ne $sourceDigest -or
        $evidence.archiveSha256 -ne $byPath[[string]$kitInfo.nominatimIndexArchive].SHA256 -or
        $evidence.routingSha256 -ne $byPath['payload/TerraSys/products/routing/valhalla/valhalla_tiles.tar'].SHA256) {
      throw 'Shared index evidence does not match this offline snapshot.'
    }
  } elseif ([int]$kitInfo.schemaVersion -ge 6) { throw 'Shared index snapshot evidence is missing.' }
  else { $rebuildReady = $false }
}
if ($kitInfo.nominatimIndexIncluded -and -not ($entries.Path -contains $kitInfo.nominatimIndexArchive)) {
  throw "Offline-kit metadata references a missing Nominatim index archive."
}
$cartoReady = [bool]$kitInfo.osmCartoIncluded
if ($kitInfo.osmCartoIncluded) {
  $cartoManifestPath = Join-Path $kit "payload\TerraSys\products\osm-carto\osm-carto.manifest.json"
  if (-not (Test-Path -LiteralPath $cartoManifestPath -PathType Leaf)) {
    throw "OSM Carto offline-kit manifest is missing."
  }
  $cartoManifest = Get-Content -Encoding UTF8 -Raw -LiteralPath $cartoManifestPath | ConvertFrom-Json
  $cartoSource = "payload/TerraSys/$(([string]$cartoManifest.source.file).Replace('\', '/').TrimStart('/'))"
  if ($cartoManifest.source.PSObject.Properties['sha256'] -and
      (-not $byPath.ContainsKey($cartoSource) -or $cartoManifest.source.sha256 -ne $byPath[$cartoSource].SHA256)) {
    throw 'Carto source does not match the active renderer manifest.'
  }
  if ([int]$kitInfo.schemaVersion -ge 6 -and (
      -not $cartoManifest.source.sha256 -or -not (Test-ArchivedIndexInputs $cartoManifest.source.inputs) -or
      @($cartoManifest.source.regions).Count -ne $enabledSources.Count -or
      @($enabledSources.Keys | Where-Object { $_ -cnotin $cartoManifest.source.regions }).Count)) {
    Write-Warning 'Carto inputs do not match the enabled map versions. A complete renderer snapshot is required.'
    $cartoReady = $false
    $rebuildReady = $false
  }
  foreach ($relative in @(
    [string]$kitInfo.osmCartoArchive,
    "payload/TerraSys/products/osm-carto/osm-carto.manifest.json",
    $cartoSource
  )) {
    if (-not $relative -or -not $byPath.ContainsKey($relative) -or [int64]$byPath[$relative].Bytes -le 0) {
      throw "OSM Carto offline-kit payload is incomplete: $relative"
    }
  }
}

if ($kitInfo.advancedCapabilities) {
  $advancedReady = [int]$kitInfo.schemaVersion -ge 6 -and $projectComplete -and $hasEvidence -and $kitInfo.nominatimIndexIncluded -and $cartoReady -and $zimReady
  $grids = @($entries | Where-Object { $_.Path -like 'payload/TerraSys/products/elevation/*.hgt' })
  $elevationProbe = Get-ArchivedElevationProbe $grids
  $gridNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($grid in $grids) {
    if ($grid.Path -cnotmatch '^payload/TerraSys/products/elevation/(?:(?<lat>[NS]\d{2})/\k<lat>|[NS]\d{2})[EW]\d{3}\.hgt$' -or
        [int64]$grid.Bytes -notin @(2884802,25934402) -or
        -not $gridNames.Add([IO.Path]::GetFileName($grid.Path))) { $elevationProbe = $null }
  }
  $elevationManifest = 'payload/TerraSys/products/elevation/elevation.manifest.json'
  if ($byPath.ContainsKey($elevationManifest)) {
    $coverage = Read-VerifiedJson $elevationManifest
    foreach ($gridName in $coverage.files) {
      if (-not $gridNames.Contains($gridName)) { $elevationProbe = $null }
    }
  }
  if (-not $elevationProbe) {
    Write-Warning 'No usable elevation sample or incomplete grid coverage in the archived grids.'
    $advancedReady = $false
  }
  if ($advancedReady) {
    # These exact paths are used by startup, Compose and the recovery drill.
    $required = @('products/encyclopedia/wikipedia_zh_all_mini_2026-05.zim',
      'products/encyclopedia/wikivoyage_zh_all_maxi_2026-06.zim',
      'products/routing/valhalla/valhalla_tiles.tar','products/routing/valhalla/valhalla.json',
      'products/routing/valhalla/admins.sqlite','products/routing/valhalla/timezones.sqlite',
      'products/routing/valhalla/default_speeds.json','products/routing/valhalla/file_hashes.txt')
    foreach ($file in @($required | ForEach-Object { "payload/TerraSys/$_" }) + @($kitInfo.nominatimIndexArchive, $kitInfo.osmCartoArchive)) {
      if (-not $byPath.ContainsKey($file) -or [int64]$byPath[$file].Bytes -lt 1) { $advancedReady = $false }
    }
  }
  $rebuildReady = $rebuildReady -and $advancedReady
}
$capabilities = @('personal')
# Preserve each proven data asset even when an older startup script needs refreshing.
if ($zimReady) { $capabilities += 'verified-zim' }
if ($elevationProbe) { $capabilities += 'usable-elevation' }
if ($rebuildReady) { $capabilities += 'rebuild-ready' }
if ($imagesComplete) { $capabilities += 'images' }
if ($kitInfo.nominatimIndexIncluded) { $capabilities += 'nominatim' }
if ($cartoReady) { $capabilities += 'carto' }
if ($advancedReady) { $capabilities += 'advanced' }
if ($hasEvidence) { $capabilities += 'index-evidence' }
$verification = [ordered]@{
  capabilities = $capabilities
  schemaVersion = 3
  advancedReady = $advancedReady
  status = "verified"
  projectComplete = $projectComplete
  rebuildReady = $rebuildReady
  verifiedAt = (Get-Date).ToUniversalTime().ToString("o")
  manifestSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $manifestPath).Hash.ToLowerInvariant()
  files = $entries.Count
  bytes = $verifiedBytes
}
if (-not $NoReceipt) {
  $verificationTempPath = "$verificationPath.tmp"
  $verificationJson = $verification | ConvertTo-Json -Depth 5
  [IO.File]::WriteAllText($verificationTempPath, $verificationJson, [Text.UTF8Encoding]::new($false))
  Move-Item -LiteralPath $verificationTempPath -Destination $verificationPath -Force
}

[pscustomobject]@{
  Status = "verified"
  Capabilities = $capabilities
  ProjectComplete = $projectComplete
  RebuildReady = $rebuildReady
  AdvancedReady = $advancedReady
  ElevationProbe = $elevationProbe
  Kit = $kit
  Files = $entries.Count
  Bytes = $verifiedBytes
  GiB = [math]::Round($verifiedBytes / 1GB, 2)
}
