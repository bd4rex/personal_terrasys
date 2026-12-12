param(
  [ValidateRange(1, 100000)][int]$Keep = 14,
  [switch]$PassThru,
  [string]$MirrorRoot = $env:TERRASYS_BACKUP_MIRROR
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$backupRoot = Join-Path $root "backups"
$id = [guid]::NewGuid().ToString('N')
$timestamp = (Get-Date -Format "yyyyMMdd-HHmmss-fffffff") + "-$id"
$target = Join-Path $backupRoot $timestamp
$stage = Join-Path $backupRoot ".pending-$id"
$dumpFile = Join-Path $stage "terrasys.dump"
$containerPath = "/tmp/terrasys-backup-$id.dump"
$mediaRoot = Join-Path $root "data\media"

function Assert-NativeSuccess([string]$Operation) {
  if ($LASTEXITCODE -ne 0) { throw "$Operation failed with exit code $LASTEXITCODE." }
}

function Normalize-DirectoryPath([string]$Path) {
  $full = [IO.Path]::GetFullPath($Path)
  $pathRoot = [IO.Path]::GetPathRoot($full)
  if ($full -eq $pathRoot) { return $full }
  return $full.TrimEnd([char[]]@('\', '/'))
}

function Test-ChildDirectory([string]$Candidate, [string]$Parent) {
  $comparison = if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
  $normalizedCandidate = Normalize-DirectoryPath $Candidate
  $normalizedParent = Normalize-DirectoryPath $Parent
  $prefix = $normalizedParent + [IO.Path]::DirectorySeparatorChar
  return $normalizedCandidate.StartsWith($prefix, $comparison)
}

function Get-BackupEntry([string]$Path, [string]$Relative) {
  $file = Get-Item -LiteralPath $Path
  return [pscustomobject]@{
    Path = $Relative
    Bytes = $file.Length
    SHA256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
  }
}

$recoveryRoot = Join-Path $root 'data/restore-recovery'
New-Item -ItemType Directory -Force -Path $backupRoot, $recoveryRoot | Out-Null
# Use the same exclusive lock as restore, including interrupted recovery.
$operationLock = [IO.File]::Open((Join-Path $recoveryRoot 'operation.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
try {
  if (Test-Path -LiteralPath (Join-Path $recoveryRoot 'active.json')) { throw 'Recover the interrupted restore before backing up.' }
  if (Test-Path -LiteralPath (Join-Path $recoveryRoot 'offline.json')) { throw 'Finish the offline restore before backing up.' }
  New-Item -ItemType Directory -Path $stage | Out-Null
  Write-Host "Creating PostGIS backup..."
  # Keep the exporting transaction open until pg_dump has imported its snapshot.
  # Only a successful dump publishes the unique file that docker cp will read.
  $snapshotSql = @'
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT pg_export_snapshot() AS snapshot_id \gset
\setenv TERRASYS_SNAPSHOT :snapshot_id
\! pg_dump -U gis -d terrasys -Fc --snapshot="$TERRASYS_SNAPSHOT" -f __DUMP__.part && mv __DUMP__.part __DUMP__
SELECT json_build_object('counts', json_build_object(
  'places', (SELECT count(*) FROM app.places), 'tracks', (SELECT count(*) FROM app.tracks),
  'media', (SELECT count(*) FROM app.media), 'collections', (SELECT count(*) FROM app.collections),
  'referencePlaces', (SELECT count(*) FROM app.reference_places)),
  'files', COALESCE(json_agg(ref), '[]'::json)) FROM
  (SELECT DISTINCT stored_path, byte_size, sha256 FROM app.media ORDER BY stored_path) AS ref;
COMMIT;
'@
  $snapshotSql = $snapshotSql.Replace('__DUMP__', $containerPath).Replace([string][char]13, '')
  $inventory = $snapshotSql | docker exec -i terrasys-postgis psql -X -qAt -v ON_ERROR_STOP=1 -U gis -d terrasys
  Assert-NativeSuccess "Reading the backup snapshot"
  $snapshot = ($inventory -join [Environment]::NewLine) | ConvertFrom-Json
  if ($null -eq $snapshot -or -not $snapshot.PSObject.Properties['files'] -or $snapshot.files -isnot [array]) {
    throw 'Missing database media inventory.'
  }
  docker cp "terrasys-postgis:$containerPath" $dumpFile | Out-Host
  Assert-NativeSuccess "Copying the PostgreSQL dump"
  if ((Get-Item -LiteralPath $dumpFile).Length -lt 1024) {
    throw "Database backup is unexpectedly small."
  }

  $entries = [Collections.Generic.List[object]]::new()
  $entries.Add((Get-BackupEntry $dumpFile 'terrasys.dump'))
  if ($snapshot.PSObject.Properties['counts']) {
    $countsPath = Join-Path $stage 'counts.json'
    [IO.File]::WriteAllText($countsPath, ($snapshot.counts | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
    $entries.Add((Get-BackupEntry $countsPath 'counts.json'))
  }
  $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($ref in $snapshot.files) {
    $relative = ([string]$ref.stored_path).Replace('\', '/')
    $segments = $relative.Split('/')
    if ([IO.Path]::IsPathRooted($relative) -or $relative.Contains(':') -or $segments -contains '' -or
        $segments -contains '.' -or $segments -contains '..' -or -not $seen.Add($relative)) {
      throw "Invalid or conflicting media reference in the snapshot: $relative"
    }
    $source = Join-Path $mediaRoot $relative
    $copy = Join-Path $stage "media/$relative"
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $copy) | Out-Null
    Copy-Item -LiteralPath $source -Destination $copy -ErrorAction Stop
    $entry = Get-BackupEntry $copy "media/$relative"
    if ($entry.Bytes -ne [int64]$ref.byte_size -or $entry.SHA256 -ne [string]$ref.sha256) {
      throw "Media changed or is corrupt: $relative"
    }
    $entries.Add($entry)
  }
  [IO.File]::WriteAllText((Join-Path $stage 'manifest.json'), (ConvertTo-Json -InputObject $entries.ToArray() -Depth 4), [Text.UTF8Encoding]::new($false))
  if (-not (Test-ChildDirectory $stage $backupRoot) -or -not (Test-ChildDirectory $target $backupRoot)) {
    throw 'Invalid backup publication path.'
  }
  [IO.Directory]::Move($stage, $target)

  if ($MirrorRoot) {
    $mirrorRootFull = Normalize-DirectoryPath $MirrorRoot
    New-Item -ItemType Directory -Force -Path $mirrorRootFull | Out-Null
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
      $projectDevice = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($root))
      $mirrorDevice = [IO.Path]::GetPathRoot($mirrorRootFull)
    }
    else {
      $projectDevice = (& stat -c '%d' -- $root).Trim()
      $mirrorDevice = (& stat -c '%d' -- $mirrorRootFull).Trim()
      Assert-NativeSuccess "Inspecting backup filesystems"
    }
    if ($projectDevice -eq $mirrorDevice) {
      throw "Backup mirror must be on a different filesystem from the project."
    }
    $mirrorTarget = Join-Path $mirrorRootFull $timestamp
    if (Test-Path -LiteralPath $mirrorTarget) { throw 'Backup mirror destination already exists.' }
    Copy-Item -LiteralPath $target -Destination $mirrorTarget -Recurse -Force
    Write-Host "Backup mirrored to: $mirrorTarget"
  }

  $resolvedBackupRoot = Normalize-DirectoryPath (Resolve-Path $backupRoot).Path
  Get-ChildItem -LiteralPath $backupRoot -Directory | Where-Object {
    $_.Name -match '^\d{8}-\d{6}(-\d{7}-[a-f0-9]{32})?$' -and $_.Name -ne $timestamp -and
    (Test-Path -LiteralPath (Join-Path $_.FullName 'manifest.json') -PathType Leaf)
  } | Sort-Object Name -Descending | Select-Object -Skip ($Keep - 1) | ForEach-Object {
    $resolved = (Resolve-Path $_.FullName).Path
    if (-not (Test-ChildDirectory -Candidate $resolved -Parent $resolvedBackupRoot)) {
      throw "Refusing to remove backup outside $resolvedBackupRoot"
    }
    Remove-Item -LiteralPath $resolved -Recurse -Force
  }

  Write-Host "Backup created: $target"
  if ($PassThru) { Get-Item -LiteralPath $target }
}
finally {
  try {
    if ((Test-Path -LiteralPath $stage) -and (Test-ChildDirectory $stage $backupRoot) -and
        [IO.Path]::GetFileName($stage) -eq ".pending-$id") {
      Remove-Item -LiteralPath $stage -Recurse -Force
    }
    docker exec terrasys-postgis rm -f $containerPath "$containerPath.part" 2>$null | Out-Null
  }
  finally { $operationLock.Dispose() }
}
