param(
  [Parameter(Mandatory = $true)]
  [string]$KitDirectory,
  [switch]$SkipDockerImages
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot "offline-kit-support.ps1")
$offlineRoot = [IO.Path]::GetFullPath((Join-Path $root "offline-kit")).TrimEnd([char[]]@('\', '/'))
$kit = [IO.Path]::GetFullPath($KitDirectory).TrimEnd([char[]]@('\', '/'))
if (-not $kit.StartsWith("$offlineRoot$([IO.Path]::DirectorySeparatorChar)", $(if ([IO.Path]::DirectorySeparatorChar -eq "\") { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }))) {
  throw "KitDirectory must be an existing child of $offlineRoot."
}
if ([IO.Path]::GetDirectoryName($kit) -ne $offlineRoot -or [IO.Path]::GetFileName($kit).StartsWith('.')) {
  throw 'Refresh expects an offline-kit directory directly under the project offline-kit root.'
}
$original = $kit
$previous = Join-Path $offlineRoot ('.refresh-old-' + [IO.Path]::GetFileName($original))
$stage = Join-Path $offlineRoot ('.refresh-new-' + [guid]::NewGuid().ToString('N'))
$lock = [IO.File]::Open((Join-Path $offlineRoot '.retention.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
try {
# Recover a process interruption between the two directory renames.
if (Test-Path -LiteralPath $previous) {
  if (-not (Test-Path -LiteralPath $original)) { [IO.Directory]::Move($previous, $original) }
  else { throw "A previous refresh left a recovery copy at $previous. Check both versions before refreshing again." }
}
if (-not (Test-Path -LiteralPath (Join-Path $kit "kit-info.json") -PathType Leaf)) {
  throw "The target is not a complete offline kit: $kit"
}

$utf8 = New-Object Text.UTF8Encoding($false)
$infoPath = Join-Path $kit "kit-info.json"
$info = Get-Content -Encoding UTF8 -Raw -LiteralPath $infoPath | ConvertFrom-Json
$contract = Get-TerraSysOfflineKitContract -Root $root
$images = @(Get-TerraSysOfflineKitImages -Root $root)
if ($SkipDockerImages -and $info.PSObject.Properties['includesDockerImages'] -and $info.includesDockerImages) {
  $existingImages = if ($info.PSObject.Properties['dockerImages']) { @($info.dockerImages) } else { @() }
  $missingImages = @(Get-TerraSysOfflineKitMissingImages -Contract $contract -Images $existingImages)
  if ($missingImages.Count) {
    throw "Cannot skip Docker image refresh: the existing image inventory is missing $($missingImages -join ', '). Refresh with Docker images before upgrading this kit."
  }
}

$verifier = Join-Path $PSScriptRoot "verify-offline-kit.ps1"
$oldVerification = & $verifier -KitDirectory $original -NoReceipt
$oldEntries = Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $original 'manifest.json') | ConvertFrom-Json
$covered = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
foreach ($entry in $oldEntries) { [void]$covered.Add(([string]$entry.Path).Replace('\','/')) }
foreach ($file in Get-ChildItem -LiteralPath $original -Recurse -File -Force) {
  $relative = $file.FullName.Substring($original.Length + 1).Replace('\','/')
  if ($relative -in @('manifest.json', 'verification.json', 'verification.json.tmp') -or $covered.Contains($relative)) { continue }
  # Older Linux manifests skipped dotfiles. Regenerate only those which also
  # exist in the source project. Never discard an unknown local file on swap.
  if ($relative -match '^payload/TerraSys/(.+)$' -and $file.Name.StartsWith('.') -and
      (Test-Path -LiteralPath (Join-Path $root $Matches[1]) -PathType Leaf) -and
      (Get-FileHash -LiteralPath $file.FullName).Hash -eq (Get-FileHash -LiteralPath (Join-Path $root $Matches[1])).Hash) {
    continue
  }
  throw "Unlisted file in the original kit. Preserve it separately before refreshing: $relative"
}
$kit = $stage
$payload = Join-Path $stage "payload/TerraSys"
$infoPath = Join-Path $stage 'kit-info.json'
New-Item -ItemType Directory -Path $stage | Out-Null
New-Item -ItemType Directory -Path (Join-Path $stage 'docker') | Out-Null

Copy-TerraSysOfflineProject -Root $root -Destination $payload

# Keep map catalogs, overrides and derived files from the same publication.
# Skip even newly introduced overrides that were absent on the source host.
if ($info.PSObject.Properties['regionPacks'] -and $info.regionPacks) {
  foreach ($catalogName in @('map-catalog','region-catalog','world-region-catalog','world-region-source-overrides')) {
    $relative = "payload/TerraSys/web/config/$catalogName.json"
    $candidate = Join-Path $stage $relative
    if ($covered.Contains($relative)) {
      New-Item -ItemType Directory -Force -Path (Split-Path -Parent $candidate) | Out-Null
      Copy-Item -LiteralPath (Join-Path $original $relative) -Destination $candidate -Force
    }
    elseif (Test-Path -LiteralPath $candidate) { Remove-Item -LiteralPath $candidate -Force }
  }
}

Copy-Item -LiteralPath (Join-Path $root "docs\OFFLINE_RECOVERY.md") -Destination (Join-Path $kit "README-OFFLINE.md") -Force
Copy-Item -LiteralPath (Join-Path $root "scripts\restore-offline-kit.ps1") -Destination (Join-Path $kit "restore-offline-kit.ps1") -Force
Copy-Item -LiteralPath (Join-Path $root "scripts\verify-offline-kit.ps1") -Destination (Join-Path $kit "verify-offline-kit.ps1") -Force

if (-not $SkipDockerImages) {
  Write-Host "Refreshing Docker image archive..."
  $imageIds = Get-TerraSysOfflineImageIds -Root $root -Images $images
  $archive = Join-Path $kit "docker/terrasys-images.tar"
  $stagedArchive = "$archive.staged"
  $saveIds = @($imageIds.Values | Select-Object -Unique)
  docker save --output $stagedArchive @saveIds
  if ($LASTEXITCODE -ne 0) { throw "Docker image export failed; previous archive retained." }
  Move-Item -LiteralPath $stagedArchive -Destination $archive -Force
}

if ([int]$info.schemaVersion -lt 5) { $info | Add-Member -NotePropertyName schemaVersion -NotePropertyValue 5 -Force }
if (-not $SkipDockerImages) {
  $info | Add-Member -NotePropertyName includesDockerImages -NotePropertyValue $true -Force
  $info | Add-Member -NotePropertyName dockerImages -NotePropertyValue $images -Force
  $info | Add-Member -NotePropertyName dockerImageIds -NotePropertyValue $imageIds -Force
}
$info | Add-Member -NotePropertyName refreshedAt -NotePropertyValue ([DateTimeOffset]::Now.ToUniversalTime().ToString("o")) -Force
[IO.File]::WriteAllText($infoPath, ($info | ConvertTo-Json -Depth 8), $utf8)

# Fresh project files are fully independent of the original. Link only immutable,
# retained payloads after all writes. On filesystems without hard links, copy.
Write-Host "Hashing refreshed offline kit..."
$manifestPath = Join-Path $kit "manifest.json"
$manifest = @(Get-ChildItem -LiteralPath $kit -Recurse -File -Force |
  Sort-Object FullName |
  ForEach-Object {
    $hash = Get-FileHash -Algorithm SHA256 -LiteralPath $_.FullName
    [ordered]@{
      Path = $_.FullName.Substring($kit.Length + 1).Replace('\', '/')
      Bytes = $_.Length
      SHA256 = $hash.Hash.ToLowerInvariant()
    }
  })
$retained = [Collections.Generic.List[object]]::new()
foreach ($entry in $oldEntries) {
  $relative = ([string]$entry.Path).Replace('\', '/')
  if ($relative -in @('verification.json', 'verification.json.tmp')) { continue }
  $destination = Join-Path $kit $relative
  if (Test-Path -LiteralPath $destination) { continue }
  $source = Join-Path $original $relative
  New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destination) | Out-Null
  try { New-Item -ItemType HardLink -Path $destination -Target $source -ErrorAction Stop | Out-Null }
  catch { Copy-Item -LiteralPath $source -Destination $destination -ErrorAction Stop }
  $retained.Add($entry)
}
# Preserve the old digests for every retained file, including the nested backup.
[IO.File]::WriteAllText($manifestPath, (ConvertTo-Json -InputObject ($manifest + $retained.ToArray()) -Depth 4), $utf8)
$result = & $verifier -KitDirectory $stage
if (@($oldVerification.Capabilities | Where-Object { $_ -notin $result.Capabilities }).Count) {
  throw 'Refusing to replace a recovery kit with a less capable refresh.'
}
if ($info.PSObject.Properties['regionPacks'] -and $info.regionPacks) {
  # Use the current host's loader, never an executable from the archive.
  . (Join-Path $PSScriptRoot 'catalog-utils.ps1')
  $catalogIds = @((Get-TerraSysExpandedCatalog -Root $payload).datasets.id)
  foreach ($pack in $info.regionPacks) {
    if ($pack.id -cnotin $catalogIds) { throw "Refreshed catalog cannot resolve archived map: $($pack.id)" }
  }
}
if ([IO.Path]::GetDirectoryName($stage) -ne $offlineRoot -or [IO.Path]::GetDirectoryName($previous) -ne $offlineRoot) {
  throw 'Unsafe refresh publication path.'
}
[IO.Directory]::Move($original, $previous)
try { [IO.Directory]::Move($stage, $original) }
catch {
  if (-not (Test-Path -LiteralPath $original)) { [IO.Directory]::Move($previous, $original) }
  throw
}
Remove-Item -LiteralPath $previous -Recurse -Force
$result.Kit = $original
$result
Write-Host "Offline recovery kit refreshed: $original"
}
finally {
  try {
    if ([IO.Path]::GetDirectoryName($stage) -eq $offlineRoot -and [IO.Path]::GetFileName($stage) -match '^\.refresh-new-[a-f0-9]{32}$' -and
        (Test-Path -LiteralPath $stage -PathType Container)) {
      Remove-Item -LiteralPath $stage -Recurse -Force
    }
  }
  finally { $lock.Dispose() }
}
