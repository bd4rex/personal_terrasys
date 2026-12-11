param(
  [int]$Keep = 1,
  [switch]$KeepFailed
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$kitRoot = Join-Path $root "offline-kit"
if (-not (Test-Path -LiteralPath $kitRoot -PathType Container)) { exit 0 }

$resolvedRoot = (Resolve-Path -LiteralPath $kitRoot).Path.TrimEnd([char[]]@('\', '/'))
$pathComparison = if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
$rootPrefix = $resolvedRoot + [IO.Path]::DirectorySeparatorChar
$lock = [IO.File]::Open((Join-Path $resolvedRoot '.retention.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
try {
$directories = @(Get-ChildItem -LiteralPath $resolvedRoot -Directory -Force | Where-Object { -not $_.Name.StartsWith('.') })
$full = [Collections.Generic.HashSet[string]]::new()
$valid = @($directories | Where-Object {
  if ($_.Name.EndsWith(".failed", [StringComparison]::OrdinalIgnoreCase)) { return $false }
  $manifestPath = Join-Path $_.FullName "manifest.json"
  $verificationPath = Join-Path $_.FullName "verification.json"
  if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf) -or
      -not (Test-Path -LiteralPath $verificationPath -PathType Leaf)) { return $false }
  try {
    $verification = Get-Content -Raw -LiteralPath $verificationPath | ConvertFrom-Json
    if ($verification.status -ne "verified" -or
        $verification.manifestSha256 -ne (Get-FileHash -Algorithm SHA256 -LiteralPath $manifestPath).Hash.ToLowerInvariant()) { return $false }
    if (-not $verification.PSObject.Properties['rebuildReady']) { return $false }
    if ($verification.rebuildReady) {
      [void]$full.Add($_.FullName)
    } elseif (Test-Path -LiteralPath (Join-Path $_.FullName 'docker/terrasys-images.tar') -PathType Leaf) {
      # Receipts from older kits may not classify their archived images.
      return $false
    }
    return $true
  }
  catch { return $false }
} | Sort-Object Name -Descending)

if ($valid.Count -lt 1) { throw "Refusing to prune offline kits because no verified kit was found." }
$remove = New-Object System.Collections.Generic.List[IO.DirectoryInfo]
$retain = @($valid | Select-Object -First ([math]::Max(1, $Keep)))
$complete = @($valid | Where-Object { $full.Contains($_.FullName) })
if ($complete.Count -gt 0) {
  $retain += $complete[0]
  # A stale receipt alone must never authorize removal of another complete kit.
  if ($complete.Count -gt 1) {
    $check = & (Join-Path $PSScriptRoot 'verify-offline-kit.ps1') -KitDirectory $complete[0].FullName -NoReceipt
    if (-not $check.RebuildReady) { throw 'No verified replacement for the previous complete kit.' }
  }
}
foreach ($directory in $valid) {
  if ($retain.FullName -notcontains $directory.FullName) { $remove.Add($directory) }
}
if (-not $KeepFailed) {
  foreach ($directory in @($directories | Where-Object { $_.Name.EndsWith(".failed", [StringComparison]::OrdinalIgnoreCase) })) { $remove.Add($directory) }
}

foreach ($directory in $remove | Sort-Object FullName -Unique) {
  $resolved = (Resolve-Path -LiteralPath $directory.FullName).Path
  if (-not $resolved.StartsWith($rootPrefix, $pathComparison)) {
    throw "Refusing to remove an offline kit outside $resolvedRoot"
  }
  Write-Host "Removing old offline kit: $resolved"
  Remove-Item -LiteralPath $resolved -Recurse -Force
}

Write-Host "Offline-kit retention complete. Kept $(@($retain.FullName | Sort-Object -Unique).Count) verified kits."
}
finally { $lock.Dispose() }
