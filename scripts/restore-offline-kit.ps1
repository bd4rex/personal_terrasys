param(
  [Parameter(Mandatory=$true)][string]$KitDirectory,
  [Parameter(Mandatory=$true)][string]$TargetDirectory,
  [switch]$SkipImageLoad,
  [switch]$PrepareOnly,
  [switch]$Resume
)

$ErrorActionPreference = 'Stop'
if ($Resume -and $PrepareOnly) { throw 'Resume is for full recovery only.' }
$kit = (Resolve-Path -LiteralPath $KitDirectory).Path
$target = [IO.Path]::GetFullPath($TargetDirectory).TrimEnd([char[]]@('\','/'))
$payload = Join-Path $kit 'payload/TerraSys'
$dockerDirectory = Join-Path $kit 'docker'
$manifestPath = Join-Path $kit 'manifest.json'
if (-not (Test-Path -LiteralPath $payload -PathType Container)) { throw "Offline-kit payload is missing: $payload" }
if (-not $Resume -and (Test-Path -LiteralPath $target) -and @(Get-ChildItem -LiteralPath $target -Force).Count) {
  throw "Target directory must be empty: $target"
}

# Use the verified manifest as the sole source of copy instructions. In
# particular, a previously used payload directory may contain a local .env.
$manifestHash = (Get-FileHash -LiteralPath $manifestPath).Hash
$verification = & (Join-Path $PSScriptRoot 'verify-offline-kit.ps1') -KitDirectory $kit -NoReceipt
$kitInfo = Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $kit 'kit-info.json') | ConvertFrom-Json
$entries = Get-Content -Encoding UTF8 -Raw -LiteralPath $manifestPath | ConvertFrom-Json
if ((Get-FileHash -LiteralPath $manifestPath).Hash -ne $manifestHash) { throw 'The kit changed during verification.' }
$comparison = if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
$files = [Collections.Generic.Dictionary[string,object]]::new($comparison)
foreach ($entry in $entries) {
  $name = ([string]$entry.Path).Replace('\','/')
  if (-not $name.StartsWith('payload/TerraSys/', [StringComparison]::Ordinal)) { continue }
  $relative = $name.Substring('payload/TerraSys/'.Length)
  if ($relative -match '^(?:services/)?(?:\.env|(?:docker-)?compose\.override\.ya?ml)$' -or
      $relative -match '^data/restore-recovery/' -or $files.ContainsKey($relative)) {
    throw "Unexpected host state or conflicting path in recovery payload: $relative"
  }
  $files[$relative] = $entry
}
if (-not $files.Count) { throw 'The recovery manifest has no project files.' }
if (-not $SkipImageLoad -and -not $kitInfo.includesDockerImages) {
  throw 'This kit has no Docker image archive. Supply images separately with -SkipImageLoad.'
}

function Copy-VerifiedPayload {
  foreach ($relative in $files.Keys) {
    $file = Join-Path $payload $relative
    $destination = Join-Path $target $relative
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destination) | Out-Null
    Copy-Item -LiteralPath $file -Destination $destination -Force
    if ((Get-FileHash -LiteralPath $destination).Hash -ne $files[$relative].SHA256) {
      throw "Restored file checksum mismatch: $relative"
    }
  }
}

function Request-IndexValidation {
  if ($kitInfo.advancedCapabilities -and [int]$kitInfo.schemaVersion -ge 6) {
    $maintenance = Join-Path $target 'data/maintenance'
    New-Item -ItemType Directory -Force -Path $maintenance | Out-Null
    $request = @{ volume = 'services_terrasys_nominatim_data'; attempts = 120 }
    [IO.File]::WriteAllText((Join-Path $maintenance 'validate-shared-index.json'), ($request | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
  }
}

if ($PrepareOnly) {
  # Legacy extraction has no dependency on the archived script version.
  Copy-VerifiedPayload
  if (-not $SkipImageLoad) {
    docker load --input (Join-Path $dockerDirectory 'terrasys-images.tar') | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'Loading offline Docker images failed.' }
  }
  Request-IndexValidation
  Write-Host "Offline payload restored to: $target"
  Write-Host 'No services or volumes were started.'
  return
}

if (-not $verification.ProjectComplete -or ($kitInfo.advancedCapabilities -and -not $verification.AdvancedReady)) {
  throw 'Full restore requires a complete project and all declared capabilities. Use -PrepareOnly for extraction.'
}
# The standalone kit entry point lives outside the payload. Load only helpers
# known to be covered by the verified manifest.
. (Join-Path $payload 'scripts/recovery-checks.ps1')
. (Join-Path $payload 'scripts/recovery-images.ps1')
. (Join-Path $payload 'scripts/map-version-utils.ps1')
$journal = Join-Path $target 'data/restore-recovery/offline.json'
if ($Resume) {
  if (-not (Test-Path -LiteralPath $journal -PathType Leaf)) { throw 'This target has no offline recovery to resume.' }
  Assert-TerraSysRecoveryEnvironment
}
else { Assert-TerraSysEmptyRecoveryEngine }

$lease = Enter-TerraSysServiceStart $target -ForRestore
try {
  if ($Resume) {
    $recovery = Get-Content -Encoding UTF8 -Raw -LiteralPath $journal | ConvertFrom-Json
    if ($recovery.schemaVersion -ne 1 -or $recovery.manifest -ne $manifestHash -or $recovery.id -notmatch '^[a-f0-9]{32}$' -or
        $recovery.target -cne $target -or $recovery.databaseBackup -ne $kitInfo.databaseBackup) {
      throw 'The recovery journal does not match this kit and target.'
    }
    if ($recovery.copied) {
      # Check every immutable payload file, including the regional maps and
      # details. Routing runtime settings and the local Carto volume label
      # may be rewritten by their services after extraction.
      foreach ($relative in $files.Keys) {
        $path = Join-Path $target $relative
        if ($relative -eq 'products/osm-carto/osm-carto.manifest.json' -and $recovery.cartoRestored) {
          # Restore the immutable source declaration. The local volume name
          # is applied again when reconciling the recovered Carto volume.
          Copy-Item -LiteralPath (Join-Path $payload $relative) -Destination $path -Force
        }
        if ($relative -in @('products/routing/valhalla/valhalla.json','products/routing/valhalla/file_hashes.txt') -and
            $recovery.nominatimRestored -and (Test-Path -LiteralPath $path -PathType Leaf) -and
            (Get-Item -LiteralPath $path).Length -gt 0) { continue }
        if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-FileHash -LiteralPath $path).Hash -ne $files[$relative].SHA256) {
          throw "Restored file changed before resume: $relative"
        }
      }
    }
    $envPath = Join-Path $target 'services/.env'
    if ($recovery.envHash -and (-not (Test-Path -LiteralPath $envPath) -or (Get-FileHash -LiteralPath $envPath).Hash -ne $recovery.envHash)) {
      throw 'Recovery environment changed before resume.'
    }
  }
  else {
    $recovery = [ordered]@{
      schemaVersion=1; id=[guid]::NewGuid().ToString('N'); manifest=$manifestHash; target=$target
      databaseBackup=$kitInfo.databaseBackup; advanced=[bool]$kitInfo.advancedCapabilities
      copied=$false; images=$null; envHash=$null; nominatimRestored=$false; cartoRestored=$false; personalRestored=$false
    }
    Write-TerraSysMapJournal $journal $recovery
  }
  if (-not $recovery.copied) {
    Copy-VerifiedPayload
    $recovery.copied = $true
    Write-TerraSysMapJournal $journal $recovery
  }
  $skipLoad = $SkipImageLoad -or [bool]$recovery.images
  $loaded = Initialize-TerraSysRecoveryImages -Kit $kit -Info $kitInfo -Verification $verification -Restore -SkipImageLoad:$skipLoad
  if ($recovery.images) {
    foreach ($key in $loaded.PSObject.Properties.Name) {
      if ($loaded.$key -ne $recovery.images.$key) { throw "Image changed during recovery: $key" }
    }
  }
  $recovery.images = $loaded
  Set-TerraSysRecoveryImages -Root $target -Images $loaded -RecoveryId $recovery.id
  Write-TerraSysMapJournal $journal $recovery

  Request-IndexValidation
  & (Join-Path $target 'scripts/start-terrasys.ps1') -NoBuild -RecoveryLease $lease -RecoveryKit $kit -RecoveryFiles $files
}
finally { $lease.Dispose() }

Write-Host "Offline TerraSys recovery completed: $target"
