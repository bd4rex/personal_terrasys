function Resolve-TerraSysDockerHostPath([string]$Path) {
  # Docker Desktop can report the same bind as a host path or a Linux guest
  # path. Never let GetFullPath resolve an unknown guest path on the current drive.
  if (-not $Path -or $Path -match '[\r\n]') { throw 'Missing or invalid Docker host path.' }
  if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
    $Path = $Path.Replace('\','/')
    if ($Path -match '^/(?:run/desktop/mnt/host|host_mnt|mnt)/([a-z])(/.*)?$') {
      $Path = $Matches[1].ToUpperInvariant() + ':/' + ([string]$Matches[2]).TrimStart('/')
    }
    if ($Path -notmatch '^(?:[a-z]:/|//[^/]+/[^/]+)') { throw "Unrecognized Docker host path: $Path" }
  }
  elseif (-not $Path.StartsWith('/')) { throw "Expected an absolute Docker host path: $Path" }
  $full = [IO.Path]::GetFullPath($Path)
  if ($full -eq [IO.Path]::GetPathRoot($full)) { return $full }
  return $full.TrimEnd([IO.Path]::DirectorySeparatorChar)
}

function Test-TerraSysDockerHostPath([string]$Expected, [string]$Mounted) {
  $comparison = if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
    [StringComparison]::OrdinalIgnoreCase
  } else { [StringComparison]::Ordinal }
  return (Resolve-TerraSysDockerHostPath $Expected).Equals((Resolve-TerraSysDockerHostPath $Mounted), $comparison)
}

function Enter-TerraSysMapScope([string]$Root) {
  # The API and the maintenance worker both change the enabled map set.
  # FileShare.None denies competing opens on Windows and uses flock on Unix.
  $directory = Join-Path $Root 'data/maintenance'
  New-Item -ItemType Directory -Force -Path $directory | Out-Null
  $path = Join-Path $directory 'map-scope.lock'
  for ($tryNumber = 0; ; $tryNumber++) {
    try { return [IO.File]::Open($path, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch [IO.IOException] {
      if ($tryNumber -ge 100) { throw 'Map scope is busy. Retry after the current activation.' }
      Start-Sleep -Milliseconds 50
    }
  }
}

function Assert-TerraSysRemovalScope {
  # Recheck at execution as other queued removals can finish before this one.
  param([string]$Root, [object]$Catalog, [string]$PackId)
  $tiles = Join-Path $Root 'products/tiles/pmtiles'
  $settings = Join-Path $Root 'data/maintenance/map-pack-state.json'
  $disabled = @()
  if (Test-Path -LiteralPath $settings) {
    $disabled = @((Get-Content -Encoding UTF8 -Raw -LiteralPath $settings | ConvertFrom-Json).disabledPackIds)
  }
  if ($PackId -in $disabled -or -not (Test-Path -LiteralPath (Join-Path $tiles "$PackId.pmtiles") -PathType Leaf) -or
      -not (Test-Path -LiteralPath (Join-Path $tiles "$PackId.manifest.json") -PathType Leaf)) { return }
  foreach ($dataset in $Catalog.datasets) {
    $id = $dataset.id
    if ($id -eq $PackId -or $id -in $disabled) { continue }
    if ((Test-Path -LiteralPath (Join-Path $tiles "$id.pmtiles") -PathType Leaf) -and
        (Test-Path -LiteralPath (Join-Path $tiles "$id.manifest.json") -PathType Leaf) -and
        -not (Test-Path -LiteralPath (Join-Path $tiles "$id.activation.json"))) { return }
  }
  throw 'At least one installed map pack must remain enabled.'
}

function Write-TerraSysMapCommit {
  # The wrapper may be killed after the files have changed but before it can
  # report success. Preserve a second, transaction-bound publication record.
  param([string]$Root, [string]$PackId, [string]$JobId, [string]$ManifestHash)
  if (-not $JobId) { return }
  if ($JobId -notmatch '^[a-z0-9_-]+$') { throw 'Invalid map maintenance job id.' }
  $logs = Join-Path $Root 'data/maintenance/logs'
  New-Item -ItemType Directory -Force -Path $logs | Out-Null
  Write-TerraSysMapJournal (Join-Path $logs "$JobId.region.json") @{
    jobId=$JobId;packId=$PackId;manifestSha256=$ManifestHash
  }
}

# Fixed public filenames are retained for existing clients. The activation journal
# hides the short multi-file commit from readers and keeps immutable originals for
# idempotent recovery after exceptions, cancellation, or a host restart.
function Get-TerraSysMapPaths {
  param([string]$ProductRoot, [string]$PackId)
  if ($PackId -notmatch '^[a-z0-9][a-z0-9_-]*$') { throw "Invalid map pack id: $PackId" }
  $directory = [IO.Path]::GetFullPath($ProductRoot)
  return [pscustomobject]@{
    Root = $directory
    Journal = Join-Path $directory "$PackId.activation.json"
    Lock = Join-Path $directory ".$PackId.operation.lock"
    Names = @("$PackId.pmtiles", "$PackId.manifest.json", "$PackId.previous.pmtiles", "$PackId.previous.manifest.json")
  }
}

function Enter-TerraSysMapLock {
  param([string]$ProductRoot, [string]$PackId)
  $paths = Get-TerraSysMapPaths $ProductRoot $PackId
  New-Item -ItemType Directory -Force -Path $paths.Root | Out-Null
  try { return [IO.File]::Open($paths.Lock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
  catch { throw "Another operation is using map pack '$PackId'; retry after it completes. $($_.Exception.Message)" }
}

function Write-TerraSysMapJournal {
  param([string]$Path, [object]$Journal)
  $temporary = "$Path.$([Guid]::NewGuid().ToString('N')).tmp"
  $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($Journal | ConvertTo-Json -Depth 8))
  $stream = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
  try { $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true) }
  finally { $stream.Dispose() }
  Move-Item -LiteralPath $temporary -Destination $Path -Force
}

function Copy-TerraSysMapSnapshot {
  param([string]$Source, [string]$Destination)
  # Map archives are immutable: a hard link preserves an old inode without
  # doubling multi-gigabyte maps. Filesystems without hard links use a full copy.
  if ([IO.Path]::GetExtension($Source) -eq '.pmtiles') {
    try { New-Item -ItemType HardLink -Path $Destination -Target $Source -ErrorAction Stop | Out-Null; return }
    catch { if (Test-Path -LiteralPath $Destination) { throw } }
  }
  Copy-Item -LiteralPath $Source -Destination $Destination -Force
}

function Set-TerraSysMapFile {
  param([string]$Source, [string]$Destination, [string]$TransactionId)
  $temporary = "$Destination.activation-$TransactionId.tmp"
  if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force }
  Copy-TerraSysMapSnapshot -Source $Source -Destination $temporary
  Move-Item -LiteralPath $temporary -Destination $Destination -Force
}

function Assert-TerraSysMapVersion {
  param([string]$ProductRoot, [string]$ProductPath, [string]$ManifestPath)
  foreach ($path in @($ProductPath, $ManifestPath)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Map version file is missing: $path" }
  }
  $manifest = Get-Content -Encoding UTF8 -Raw -LiteralPath $ManifestPath | ConvertFrom-Json
  if (-not $manifest.details.file) { throw "Map version has no complete rich-detail companion: $ManifestPath" }
  $detailsName = [IO.Path]::GetFileName(([string]$manifest.details.file).Replace('\', '/'))
  $detailPath = Join-Path $ProductRoot $detailsName
  foreach ($file in @(
    @{ Path = $ProductPath; Metadata = $manifest.product },
    @{ Path = $detailPath; Metadata = $manifest.details }
  )) {
    if (-not (Test-Path -LiteralPath $file.Path -PathType Leaf)) { throw "Map archive is missing: $($file.Path)" }
    if ((Get-Item -LiteralPath $file.Path).Length -ne [int64]$file.Metadata.bytes) { throw "Map archive size does not match its manifest: $($file.Path)" }
    $stream = [IO.File]::OpenRead($file.Path)
    try {
      $header = New-Object byte[] 7
      if ($stream.Read($header, 0, 7) -ne 7 -or [Text.Encoding]::ASCII.GetString($header) -ne 'PMTiles') { throw "Invalid map archive header: $($file.Path)" }
    }
    finally { $stream.Dispose() }
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $file.Path).Hash.ToLowerInvariant() -ne ([string]$file.Metadata.sha256).ToLowerInvariant()) {
      throw "Map archive checksum does not match its manifest: $($file.Path)"
    }
  }
  return $manifest
}

function Restore-TerraSysMapActivation {
  # Caller must hold the pack lock. Originals are never consumed while restoring,
  # so this operation can itself be killed and replayed without losing a version.
  param([string]$ProductRoot, [string]$PackId)
  $paths = Get-TerraSysMapPaths $ProductRoot $PackId
  if (-not (Test-Path -LiteralPath $paths.Journal -PathType Leaf)) { return }
  $journal = Get-Content -Encoding UTF8 -Raw -LiteralPath $paths.Journal | ConvertFrom-Json
  if ($journal.schemaVersion -ne 1 -or $journal.packId -ne $PackId -or $journal.transactionId -notmatch '^[a-f0-9]{32}$' -or $journal.phase -notin @('pending', 'committed')) {
    throw "Map activation journal is invalid; preserve it for recovery: $($paths.Journal)"
  }
  $transactionRoot = Join-Path $paths.Root ".$PackId.activation-$($journal.transactionId)"
  if (@($journal.originalFiles).Count -ne $paths.Names.Count) { throw "Incomplete map activation journal: $($paths.Journal)" }
  foreach ($name in $paths.Names) {
    if (@($journal.originalFiles | Where-Object { $_.name -eq $name }).Count -ne 1) { throw "Invalid original map version list: $($paths.Journal)" }
  }
  if ($journal.phase -eq 'pending') {
    foreach ($entry in $journal.originalFiles) {
      $destination = Join-Path $paths.Root ([string]$entry.name)
      if ($entry.existed) {
        $snapshot = Join-Path $transactionRoot ([string]$entry.name)
        if (-not (Test-Path -LiteralPath $snapshot -PathType Leaf)) { throw "Map recovery snapshot is missing; journal retained: $snapshot" }
        Set-TerraSysMapFile -Source $snapshot -Destination $destination -TransactionId $journal.transactionId
      }
      elseif (Test-Path -LiteralPath $destination) { Remove-Item -LiteralPath $destination -Force }
    }
  }
  if ($journal.phase -eq 'committed' -and $journal.jobId) {
    $project = [IO.Path]::GetFullPath((Join-Path $paths.Root '../../..'))
    $hash = (Get-FileHash -LiteralPath (Join-Path $paths.Root "$PackId.manifest.json")).Hash
    Write-TerraSysMapCommit $project $PackId $journal.jobId $hash
  }
  # 'committed' is written only after all destination replacements succeed.
  # Never erase diagnostics on recovery failure. Removing the journal publishes
  # the stable pair; obsolete private snapshots may then be cleaned best-effort.
  Remove-Item -LiteralPath $paths.Journal -Force
  if (Test-Path -LiteralPath $transactionRoot) {
    $resolvedTransaction = [IO.Path]::GetFullPath($transactionRoot)
    if (-not $resolvedTransaction.StartsWith($paths.Root.TrimEnd([char[]]@('\', '/')) + [IO.Path]::DirectorySeparatorChar, [StringComparison]::Ordinal)) {
      throw "Refusing to clean a transaction outside its product root."
    }
    Remove-Item -LiteralPath $resolvedTransaction -Recurse -Force -ErrorAction SilentlyContinue
  }
  foreach ($name in $paths.Names) {
    Remove-Item -LiteralPath (Join-Path $paths.Root "$name.activation-$($journal.transactionId).tmp") -Force -ErrorAction SilentlyContinue
  }
}

function Repair-TerraSysMapActivations {
  param([string]$ProductRoot, [string]$PackId = '')
  if (-not (Test-Path -LiteralPath $ProductRoot -PathType Container)) { return }
  $ids = if ($PackId) { @($PackId) } else {
    @(Get-ChildItem -LiteralPath $ProductRoot -Filter '*.activation.json' -File | ForEach-Object { $_.Name.Substring(0, $_.Name.Length - '.activation.json'.Length) })
  }
  foreach ($id in $ids) {
    $paths = Get-TerraSysMapPaths $ProductRoot $id
    if (-not (Test-Path -LiteralPath $paths.Journal -PathType Leaf)) { continue }
    $operationLock = Enter-TerraSysMapLock $ProductRoot $id
    try { Restore-TerraSysMapActivation $ProductRoot $id }
    finally { $operationLock.Dispose() }
  }
}

function Save-TerraSysMapSource {
  param([string]$Root, [string]$PackId, [string]$Source, [string]$Digest)
  if ($PackId -notmatch '^[a-z0-9][a-z0-9_-]*$' -or $Digest -notmatch '^[0-9a-f]{64}$') { throw 'Invalid versioned source identity.' }
  $relative = "raw/osm/map-versions/$PackId/$($Digest.ToLowerInvariant()).osm.pbf"
  $archive = Join-Path $Root $relative
  if (-not (Test-Path -LiteralPath $archive -PathType Leaf)) {
    New-Item -ItemType Directory -Path (Split-Path -Parent $archive) -Force | Out-Null
    $temporary = "$archive.$([guid]::NewGuid().ToString('N')).tmp"
    try {
      # Download and extraction replace the original by rename, never in-place.
      try { New-Item -ItemType HardLink -Path $temporary -Target $Source -ErrorAction Stop | Out-Null }
      catch { Copy-Item -LiteralPath $Source -Destination $temporary }
      if ((Get-FileHash -LiteralPath $temporary).Hash -ne $Digest) { throw "Source changed during snapshot: $PackId" }
      [IO.File]::Move($temporary, $archive)
    }
    finally { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue }
  } elseif ((Get-FileHash -LiteralPath $archive).Hash -ne $Digest) { throw "Invalid archived map source: $archive" }
  return $relative
}

function Protect-TerraSysMapSources {
  # Under the pack lock, migrate legacy mutable references before replacing a PBF.
  param([string]$Root, [string]$PackId, [string]$Source)
  $paths = Get-TerraSysMapPaths (Join-Path $Root 'products/tiles/pmtiles') $PackId
  foreach ($name in @($paths.Names[1], $paths.Names[3])) {
    $path = Join-Path $paths.Root $name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
    $manifest = Get-Content -Encoding UTF8 -Raw -LiteralPath $path | ConvertFrom-Json
    if (-not $manifest.source.file -or (Join-Path $Root $manifest.source.file) -ne $Source) { continue }
    $digest = [string]$manifest.source.sha256
    $match = @($Source, "$Source.previous") | Where-Object {
      (Test-Path -LiteralPath $_ -PathType Leaf) -and (Get-FileHash -LiteralPath $_).Hash -eq $digest
    } | Select-Object -First 1
    if ($match) {
      $manifest.source.file = Save-TerraSysMapSource $Root $PackId $match $digest
      Write-TerraSysMapJournal $path $manifest
    } else { Write-Warning "Legacy PBF unavailable for $name. Rollback to this version will be refused." }
  }
}

function Assert-TerraSysMapSource {
  param([string]$ProductRoot, [object]$Manifest)
  $rootPath = [IO.Path]::GetFullPath((Join-Path $ProductRoot '../../..'))
  $relative = ([string]$Manifest.source.file).Replace('\','/')
  if (-not $relative -or [IO.Path]::IsPathRooted($relative) -or $relative.Contains(':') -or $relative.Split('/') -contains '..') {
    throw "Invalid map source path: $relative"
  }
  $source = Join-Path $rootPath $relative
  if (-not (Test-Path -LiteralPath $source -PathType Leaf) -or (Get-FileHash -LiteralPath $source).Hash -ne $Manifest.source.sha256) {
    throw "Matching source PBF unavailable for map version: $relative"
  }
}

function Enter-TerraSysCartoBuild([string]$Root) {
  $directory = Join-Path $Root 'data/maintenance'
  New-Item -ItemType Directory -Force -Path $directory | Out-Null
  return [IO.File]::Open((Join-Path $directory 'osm-carto-build.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
}

function Enter-TerraSysMapSourceRead {
  # Hold this lease from selecting all the manifests until the last PBF read.
  # Offline copies already hold the per-pack operation lock.
  param([string]$Root, [switch]$Exclusive)
  $directory = Join-Path $Root 'data/maintenance'
  New-Item -ItemType Directory -Force -Path $directory | Out-Null
  $file = Join-Path $directory 'map-source-retention.lock'
  $sharing = if ($Exclusive) { [IO.FileShare]::None } else { [IO.FileShare]::ReadWrite }
  return [IO.File]::Open($file, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, $sharing)
}

function Remove-TerraSysUnusedMapSources {
  # Caller holds the pack lock. Only archives belonging to this pack are
  # eligible. History records are audit metadata, offline kits own their copies.
  param([string]$ProductRoot, [string]$PackId)
  $paths = Get-TerraSysMapPaths $ProductRoot $PackId
  if (Test-Path -LiteralPath $paths.Journal) { return }
  $project = [IO.Path]::GetFullPath((Join-Path $paths.Root '../../..'))
  $directory = $project
  foreach ($segment in @('raw', 'osm', 'map-versions', $PackId)) {
    $directory = Join-Path $directory $segment
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) { return }
    if ((Get-Item -LiteralPath $directory -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { return }
  }
  try { $lease = Enter-TerraSysMapSourceRead $project -Exclusive }
  catch [IO.IOException] { return } # A derivative still needs an older source.
  try {
    $keep = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($stem in @($PackId, "$PackId.previous", "$PackId.staged")) {
      $path = Join-Path $paths.Root "$stem.manifest.json"
      if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        if ($stem -eq $PackId -or (Test-Path -LiteralPath (Join-Path $paths.Root "$stem.pmtiles"))) { return }
        continue
      }
      $manifest = Get-Content -Encoding UTF8 -Raw -LiteralPath $path | ConvertFrom-Json
      if ($manifest.source.sha256 -notmatch '^[a-f0-9]{64}$' -or -not $manifest.source.file) { return }
      [void]$keep.Add("$($manifest.source.sha256).osm.pbf")
      [void]$keep.Add([IO.Path]::GetFileName(([string]$manifest.source.file).Replace('\', '/')))
    }
    foreach ($archive in Get-ChildItem -LiteralPath $directory -File -Filter '*.osm.pbf') {
      if ($archive.Name -cnotmatch '^[a-f0-9]{64}\.osm\.pbf$' -or $keep.Contains($archive.Name) -or
          ($archive.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
      Remove-Item -LiteralPath $archive.FullName -Force
    }
  }
  finally { $lease.Dispose() }
}

function Invoke-TerraSysMapActivation {
  # Caller holds the pack lock throughout candidate validation and activation.
  param([string]$ProductRoot, [string]$PackId, [string]$CandidateProduct = '', [string]$CandidateManifest = '', [switch]$Rollback, [string]$TargetManifestSha256 = '', [string]$MaintenanceJobId = '')
  $paths = Get-TerraSysMapPaths $ProductRoot $PackId
  Restore-TerraSysMapActivation $ProductRoot $PackId
  if ($MaintenanceJobId -and $MaintenanceJobId -notmatch '^[a-z0-9_-]+$') { throw 'Invalid map maintenance job id.' }
  $currentProduct = Join-Path $paths.Root $paths.Names[0]
  $currentManifest = Join-Path $paths.Root $paths.Names[1]
  $previousProduct = Join-Path $paths.Root $paths.Names[2]
  $previousManifest = Join-Path $paths.Root $paths.Names[3]
  $current = $null
  if ($Rollback) {
    $current = Assert-TerraSysMapVersion $paths.Root $currentProduct $currentManifest
    if ($TargetManifestSha256) {
      if ((Get-FileHash -LiteralPath $currentManifest).Hash -eq $TargetManifestSha256) {
        Assert-TerraSysMapSource $paths.Root $current
        return
      }
      if ((Get-FileHash -LiteralPath $previousManifest).Hash -ne $TargetManifestSha256) { throw 'Rollback target changed. Select a version again.' }
    }
    $previous = Assert-TerraSysMapVersion $paths.Root $previousProduct $previousManifest
    Assert-TerraSysMapSource $paths.Root $previous
  }
  else {
    $candidate = Assert-TerraSysMapVersion $paths.Root $CandidateProduct $CandidateManifest
    Assert-TerraSysMapSource $paths.Root $candidate
    if ((Test-Path -LiteralPath $currentProduct -PathType Leaf) -and (Test-Path -LiteralPath $currentManifest -PathType Leaf)) {
      try {
        $current = Assert-TerraSysMapVersion $paths.Root $currentProduct $currentManifest
        Assert-TerraSysMapSource $paths.Root $current
      }
      catch {
        $current = $null
        Write-Warning "The existing map version is incomplete; retaining its earlier rollback version. $($_.Exception.Message)"
      }
    }
  }
  $project = [IO.Path]::GetFullPath((Join-Path $paths.Root '../../..'))
  $scopeLease = Enter-TerraSysMapScope $project
  try {
    $transactionId = [Guid]::NewGuid().ToString('N')
    $transactionRoot = Join-Path $paths.Root ".$PackId.activation-$transactionId"
    New-Item -ItemType Directory -Path $transactionRoot | Out-Null
    $originalFiles = @()
    foreach ($name in $paths.Names) {
      $source = Join-Path $paths.Root $name
      $exists = Test-Path -LiteralPath $source -PathType Leaf
      if ($exists) { Copy-TerraSysMapSnapshot -Source $source -Destination (Join-Path $transactionRoot $name) }
      $originalFiles += [ordered]@{ name = $name; existed = $exists }
    }
    $journal = [ordered]@{ schemaVersion = 1; packId = $PackId; jobId = $MaintenanceJobId; transactionId = $transactionId; phase = 'pending'; originalFiles = $originalFiles }
    Write-TerraSysMapJournal -Path $paths.Journal -Journal $journal
    try {
      if ($Rollback) {
        Set-TerraSysMapFile (Join-Path $transactionRoot $paths.Names[2]) $currentProduct $transactionId
        Set-TerraSysMapFile (Join-Path $transactionRoot $paths.Names[3]) $currentManifest $transactionId
        Set-TerraSysMapFile (Join-Path $transactionRoot $paths.Names[0]) $previousProduct $transactionId
        Set-TerraSysMapFile (Join-Path $transactionRoot $paths.Names[1]) $previousManifest $transactionId
      }
      else {
        $unchanged = $current -and $current.product.sha256 -eq $candidate.product.sha256 -and $current.details.sha256 -eq $candidate.details.sha256 -and $current.source.sha256 -eq $candidate.source.sha256
        if ($current -and -not $unchanged) {
          Set-TerraSysMapFile (Join-Path $transactionRoot $paths.Names[0]) $previousProduct $transactionId
          Set-TerraSysMapFile (Join-Path $transactionRoot $paths.Names[1]) $previousManifest $transactionId
        }
        Set-TerraSysMapFile $CandidateProduct $currentProduct $transactionId
        Set-TerraSysMapFile $CandidateManifest $currentManifest $transactionId
      }
      $journal.phase = 'committed'
      Write-TerraSysMapJournal -Path $paths.Journal -Journal $journal
    }
    catch {
      $activationError = $_
      try { Restore-TerraSysMapActivation $ProductRoot $PackId }
      catch { throw "Map activation failed and recovery must be retried before use. Journal: $($paths.Journal). $($_.Exception.Message)" }
      throw $activationError
    }
    Restore-TerraSysMapActivation $ProductRoot $PackId
  }
  finally { $scopeLease.Dispose() }
  try { Remove-TerraSysUnusedMapSources $paths.Root $PackId }
  catch { Write-Warning "Map activation succeeded. Unused PBF cleanup deferred: $($_.Exception.Message)" }
}

function Remove-TerraSysUnusedMapDetails {
  param([string]$ProductRoot, [string]$PackId)
  $paths = Get-TerraSysMapPaths $ProductRoot $PackId
  if (Test-Path -LiteralPath $paths.Journal) { return }
  $referenced = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($name in @($paths.Names[1], $paths.Names[3])) {
    $manifestPath = Join-Path $paths.Root $name
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { continue }
    $manifest = Get-Content -Encoding UTF8 -Raw -LiteralPath $manifestPath | ConvertFrom-Json
    if ($manifest.details.file) { [void]$referenced.Add([IO.Path]::GetFileName(([string]$manifest.details.file).Replace('\', '/'))) }
  }
  Get-ChildItem -LiteralPath $paths.Root -Filter "$PackId.details.*.pmtiles" -File |
    Where-Object { $_.Name -ne "$PackId.details.staged.pmtiles" -and -not $referenced.Contains($_.Name) } |
    Remove-Item -Force
}
