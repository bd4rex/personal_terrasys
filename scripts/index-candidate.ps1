# Candidate metadata and immutable source files live under runtime/index-rebuild.
# The public filenames are replaced only during a journalled activation.
function Assert-TerraSysIndexInputs {
  param([string]$Root, [object]$Manifest)
  $disabled = @()
  $settings = Join-Path $Root 'data/maintenance/map-pack-state.json'
  if (Test-Path -LiteralPath $settings) {
    $disabled = @((Get-Content -Encoding UTF8 -Raw -LiteralPath $settings | ConvertFrom-Json).disabledPackIds)
  }
  $expected = @{}
  foreach ($entry in $Manifest.inputs) {
    if (-not $entry.id -or $entry.sha256 -notmatch '^[0-9a-f]{64}$' -or $expected.ContainsKey($entry.id)) {
      throw 'Missing or duplicate shared index input.'
    }
    $expected[$entry.id] = $entry.sha256
  }
  if (-not $expected.Count) { throw 'No region inputs in candidate.' }
  $tiles = Join-Path $Root 'products/tiles/pmtiles'
  foreach ($dataset in (Get-TerraSysExpandedCatalog -Root $Root).datasets) {
    $id = [string]$dataset.id
    if ($id -in $disabled) { continue }
    $path = Join-Path $tiles "$id.manifest.json"
    $hasProduct = Test-Path -LiteralPath (Join-Path $tiles "$id.pmtiles") -PathType Leaf
    if (-not $hasProduct -and -not (Test-Path -LiteralPath $path)) { continue }
    if (-not $hasProduct -or (Test-Path -LiteralPath (Join-Path $tiles "$id.activation.json")) -or
        -not $expected.ContainsKey($id) -or (Get-Content -Encoding UTF8 -Raw -LiteralPath $path | ConvertFrom-Json).source.sha256 -ne $expected[$id]) {
      throw "Map inputs changed since candidate build: $id"
    }
    $expected.Remove($id)
  }
  if ($expected.Count) { throw 'Candidate references disabled or missing maps. Rebuild the shared indexes.' }
}

function Assert-TerraSysCandidateIdentity {
  param([string]$Root, [string]$Audit, [string]$Routing, [string]$Volume)
  $receiptPath = Join-Path $Audit 'candidate.json'
  if (-not (Test-Path -LiteralPath $receiptPath -PathType Leaf)) {
    throw 'No candidate identity record. Rebuild the shared indexes with the current scripts.'
  }
  $identity = Get-Content -Encoding UTF8 -Raw -LiteralPath $receiptPath | ConvertFrom-Json
  $manifestPath = Join-Path $Audit 'source/terrasys-core.manifest.json'
  $manifest = Get-Content -Encoding UTF8 -Raw -LiteralPath $manifestPath | ConvertFrom-Json
  if ($identity.schemaVersion -ne 1 -or $identity.volume -cne $Volume -or $identity.token -notmatch '^[a-f0-9]{32}$' -or
      (Get-FileHash -LiteralPath $manifestPath).Hash -ne $identity.manifestSha256 -or
      $manifest.product.sha256 -ne $identity.sourceSha256 -or
      (Get-FileHash -LiteralPath (Join-Path $Audit 'source/terrasys-core-latest.osm.pbf')).Hash -ne $identity.sourceSha256 -or
      (Get-FileHash -LiteralPath (Join-Path $Routing 'terrasys-core-latest.osm.pbf')).Hash -ne $identity.sourceSha256 -or
      (Get-FileHash -LiteralPath (Join-Path $Routing 'valhalla_tiles.tar')).Hash -ne $identity.routingSha256) {
    throw 'Candidate PBF, manifest or route archive changed. Rebuild before switching.'
  }
  $raw = docker volume inspect $Volume
  if ($LASTEXITCODE -ne 0 -or -not $raw) { throw "Cannot inspect candidate volume $Volume." }
  $info = (($raw -join '') | ConvertFrom-Json)[0]
  if ($info.Name -cne $Volume -or $info.Labels.'terrasys.candidate' -cne $identity.token -or
      $info.Labels.'terrasys.source' -ne $identity.sourceSha256) {
    throw 'Candidate database identity mismatch. Refusing to activate an unrelated volume.'
  }
  Assert-TerraSysIndexInputs $Root $manifest
  return $manifest
}

function Save-TerraSysPreviousCore {
  param([string]$Root, [string]$Audit, [string]$SwitchId)
  $directory = Join-Path $Audit "before-$SwitchId"
  New-Item -ItemType Directory -Path $directory | Out-Null
  $present = @()
  foreach ($leaf in @('terrasys-core-latest.osm.pbf','terrasys-core.manifest.json')) {
    $active = Join-Path $Root "raw/osm/china/$leaf"
    if (-not (Test-Path -LiteralPath $active -PathType Leaf)) { continue }
    $snapshot = Join-Path $directory $leaf
    if ($leaf.EndsWith('.pbf')) {
      try { New-Item -ItemType HardLink -Path $snapshot -Target $active -ErrorAction Stop | Out-Null }
      catch { Copy-Item -LiteralPath $active -Destination $snapshot }
    } else { Copy-Item -LiteralPath $active -Destination $snapshot }
    $present += $leaf
  }
  return $present
}

function Set-TerraSysPublishedCore {
  param([string]$Root, [object]$Record, [switch]$Rollback)
  if ($Record.candidateId -notmatch '^\d{8}-\d{6}$' -or $Record.id -notmatch '^[a-f0-9]{32}$') { throw 'Invalid candidate journal paths.' }
  $audit = Join-Path $Root "runtime/index-rebuild/$($Record.candidateId)"
  $snapshot = if ($Rollback) { Join-Path $audit "before-$($Record.id)" } else { Join-Path $audit 'source' }
  $directory = Join-Path $Root 'raw/osm/china'
  foreach ($leaf in @('terrasys-core-latest.osm.pbf','terrasys-core.manifest.json')) {
    $dest = Join-Path $directory $leaf
    if ($Rollback -and $leaf -notin $Record.originalFiles) {
      if (Test-Path -LiteralPath $dest -PathType Leaf) { Remove-Item -LiteralPath $dest -Force }
      continue
    }
    $src = Join-Path $snapshot $leaf
    $temp = "$dest.$([guid]::NewGuid().ToString('N')).tmp"
    try {
      if ($leaf.EndsWith('.pbf')) {
        try { New-Item -ItemType HardLink -Path $temp -Target $src -ErrorAction Stop | Out-Null }
        catch { Copy-Item -LiteralPath $src -Destination $temp }
      } else { Copy-Item -LiteralPath $src -Destination $temp }
      Move-Item -LiteralPath $temp -Destination $dest -Force
    } finally { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
  }
}

function Remove-TerraSysCoreSnapshots {
  param([string]$Root, [object]$Record, [switch]$Committed)
  if ($Record.candidateId -notmatch '^\d{8}-\d{6}$' -or $Record.id -notmatch '^[a-f0-9]{32}$') { return }
  $audit = Join-Path $Root "runtime/index-rebuild/$($Record.candidateId)"
  # Retain the small audit trail. Drop private copies only after journal removal.
  $dirs = @("before-$($Record.id)")
  if ($Committed) { $dirs += 'source' }
  foreach ($dir in $dirs) {
    foreach ($leaf in @('terrasys-core-latest.osm.pbf','terrasys-core.manifest.json')) {
      Remove-Item -LiteralPath (Join-Path $audit "$dir/$leaf") -Force -ErrorAction SilentlyContinue
    }
  }
}
