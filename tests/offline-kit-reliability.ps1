[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
Set-StrictMode -Version 2
$repositoryRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repositoryRoot "scripts/offline-kit-support.ps1")
. (Join-Path $repositoryRoot "scripts/recovery-images.ps1")
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("terrasys-kit-test-" + [Guid]::NewGuid().ToString("N"))
$utf8 = [Text.UTF8Encoding]::new($false)
$assertions = 0

function Assert-KitTest([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
  $script:assertions++
}

function Write-FixtureFile([string]$Path, [string]$Content = "fixture") {
  New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
  [IO.File]::WriteAllText($Path, $Content, $utf8)
}

function Write-KitManifest([string]$Kit) {
  $entries = @(Get-ChildItem -LiteralPath $Kit -Recurse -File -Force | Where-Object {
    $_.FullName -ne (Join-Path $Kit 'manifest.json') -and $_.Name -notin @("verification.json", "verification.json.tmp")
  } | ForEach-Object {
    [ordered]@{
      Path = $_.FullName.Substring($Kit.Length + 1).Replace('\', '/')
      Bytes = $_.Length
      SHA256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    }
  })
  Write-FixtureFile (Join-Path $Kit "manifest.json") (ConvertTo-Json -InputObject $entries -Depth 6)
}

try {
  $fixtureRoot = Join-Path $testRoot "source"
  $contract = Get-TerraSysOfflineKitContract -Root $repositoryRoot
  foreach ($directory in $contract.projectDirectories) {
    New-Item -ItemType Directory -Path (Join-Path $fixtureRoot $directory) -Force | Out-Null
  }
  foreach ($relative in @($contract.requiredFiles) + @($contract.rootFiles)) {
    Write-FixtureFile (Join-Path $fixtureRoot $relative)
  }
  Copy-Item -LiteralPath (Join-Path $repositoryRoot "config/offline-kit.json") -Destination (Join-Path $fixtureRoot "config/offline-kit.json") -Force
  foreach ($name in @("offline-kit-support.ps1", "refresh-offline-kit.ps1", "verify-offline-kit.ps1", "restore-offline-kit.ps1", "prune-offline-kits.ps1", "start-terrasys.ps1", "restore-terrasys.ps1")) {
    Copy-Item -LiteralPath (Join-Path $repositoryRoot "scripts/$name") -Destination (Join-Path $fixtureRoot "scripts/$name") -Force
  }
  Write-FixtureFile (Join-Path $fixtureRoot "docs/OFFLINE_RECOVERY.md")
  Write-FixtureFile (Join-Path $fixtureRoot "services/.env") "POSTGRES_PASSWORD=fixture-only"
  Write-FixtureFile (Join-Path $fixtureRoot "services/api/app/__pycache__/ignored.pyc")
  $kit = Join-Path $fixtureRoot "offline-kit/test-kit"
  $payload = Join-Path $kit "payload/TerraSys"
  Copy-TerraSysOfflineProject -Root $fixtureRoot -Destination $payload
  foreach ($relative in $contract.requiredFiles) {
    Assert-KitTest (Test-Path -LiteralPath (Join-Path $payload $relative) -PathType Leaf) "Missing required copied file: $relative"
  }
  Assert-KitTest (-not (Test-Path -LiteralPath (Join-Path $payload "services/.env"))) "Project credentials were copied."
  Assert-KitTest (-not (Test-Path -LiteralPath (Join-Path $payload "services/api/app/__pycache__/ignored.pyc"))) "Python cache was copied."
  $images = @(Get-TerraSysOfflineKitImages -Root $fixtureRoot)
  Assert-KitTest ($images -contains (Get-TerraSysToolImage -Root $fixtureRoot -Name planetiler)) "Packaged Planetiler differs from build dependency."
  Assert-KitTest (-not @($images | Where-Object { $_ -match ':latest$' }).Count) "Mutable latest image found in kit."
  Assert-KitTest ($images -contains [string]$contract.images.osmCarto) "Carto image missing from refresh image inventory."
  $nominatimDigest = ([string]$contract.images.nominatim).Split('@')[1]
  Write-FixtureFile (Join-Path $fixtureRoot "services/.env") "NOMINATIM_IMAGE=$nominatimDigest"
  Assert-KitTest (@(Get-TerraSysOfflineKitImages -Root $fixtureRoot) -contains $nominatimDigest) "Approved digest-only recovery reference was rejected."
  Write-FixtureFile (Join-Path $fixtureRoot "services/.env") "NOMINATIM_IMAGE=untrusted:latest"
  $rejected = $false
  try { Get-TerraSysOfflineKitImages -Root $fixtureRoot | Out-Null } catch { $rejected = $true }
  Assert-KitTest $rejected "Mismatched image override was accepted."
  Write-FixtureFile (Join-Path $fixtureRoot "services/.env") "POSTGRES_PASSWORD=fixture-only"
  $backup = Join-Path $payload 'backups/fixture'
  $dump = Join-Path $backup 'terrasys.dump'
  $photo = Join-Path $backup 'media/a.jpg'
  Write-FixtureFile $dump 'database'
  Write-FixtureFile $photo 'original photo'
  Write-KitManifest $backup
  Write-FixtureFile (Join-Path $kit "kit-info.json") (@{
    databaseBackup = 'fixture'
    schemaVersion = 5; advancedCapabilities = $false; operationalResources = @(); includesDockerImages = $false
    nominatimIndexIncluded = $false; osmCartoIncluded = $false
  } | ConvertTo-Json)
  Write-KitManifest $kit
  $verify = Join-Path $repositoryRoot "scripts/verify-offline-kit.ps1"
  $result = & $verify -KitDirectory $kit
  Assert-KitTest $result.ProjectComplete "Complete project was not marked project-complete."
  Assert-KitTest (-not $result.RebuildReady) "A project without Docker images was marked rebuild-ready."
  $missing = Join-Path $payload "config/planetiler/poi-details.yml"
  Remove-Item -LiteralPath $missing -Force
  Write-KitManifest $kit
  $rejected = $false
  try { & $verify -KitDirectory $kit | Out-Null } catch { $rejected = $_.Exception.Message -match "poi-details.yml" }
  Assert-KitTest $rejected "Hash-consistent kit missing rebuild input was accepted."
  Write-FixtureFile $missing
  Write-KitManifest $kit
  & $verify -KitDirectory $kit | Out-Null
  # Older startup helpers do not accept the verified-file snapshot used on resume.
  $legacyStartup = Join-Path $payload 'scripts/start-terrasys.ps1'
  Write-FixtureFile $legacyStartup 'param([IO.FileStream]$RecoveryLease, [string]$RecoveryKit)'
  Write-KitManifest $kit
  $legacyCheck = & $verify -KitDirectory $kit
  Assert-KitTest (-not $legacyCheck.ProjectComplete) 'An old startup script was allowed to enter full recovery.'
  function docker { throw 'Legacy extraction invoked Docker.' }
  $extraction = Join-Path $testRoot 'legacy-extract'
  & (Join-Path $fixtureRoot 'scripts/restore-offline-kit.ps1') -KitDirectory $kit -TargetDirectory $extraction -PrepareOnly -SkipImageLoad
  Assert-KitTest (Test-Path -LiteralPath (Join-Path $extraction 'backups/fixture/terrasys.dump')) 'Legacy verified personal data was not extractable.'
  Assert-KitTest (-not (Test-Path -LiteralPath (Join-Path $extraction 'data/restore-recovery/offline.json'))) 'Extraction started an offline recovery transaction.'
  # Run the actual refresh twice: verification.json must never hash itself into the next manifest.
  & (Join-Path $fixtureRoot "scripts/refresh-offline-kit.ps1") -KitDirectory $kit -SkipDockerImages | Out-Null
  & (Join-Path $fixtureRoot "scripts/refresh-offline-kit.ps1") -KitDirectory $kit -SkipDockerImages | Out-Null
  $result = & $verify -KitDirectory $kit
  Assert-KitTest $result.ProjectComplete "Repeated refresh broke project verification."
  Assert-KitTest (-not $result.RebuildReady) "Repeated refresh claimed missing images were present."
  $entries = Get-Content -Raw -LiteralPath (Join-Path $kit "manifest.json") | ConvertFrom-Json
  Assert-KitTest (-not ($entries.Path -contains "verification.json")) "Ephemeral verification receipt was included in manifest."

  # The archive bytes are a fixture: these tests validate declared image coverage,
  # not docker load or the contents of a real image tar archive.
  $archive = Join-Path $kit "docker/terrasys-images.tar"
  Write-FixtureFile $archive "old-image-archive-fixture"
  $infoPath = Join-Path $kit "kit-info.json"
  $info = Get-Content -Raw -LiteralPath $infoPath | ConvertFrom-Json
  $info.schemaVersion = 4
  $info.includesDockerImages = $true
  $info | Add-Member -NotePropertyName dockerImages -NotePropertyValue @("legacy/planetiler:latest") -Force
  Write-FixtureFile $infoPath ($info | ConvertTo-Json -Depth 8)
  Write-KitManifest $kit
  $legacy = & $verify -KitDirectory $kit
  Assert-KitTest (-not $legacy.ProjectComplete) "A legacy kit claimed project completeness."
  Assert-KitTest (-not $legacy.RebuildReady) "A legacy kit claimed rebuild readiness."

  $beforeInfoHash = (Get-FileHash -LiteralPath $infoPath -Algorithm SHA256).Hash
  $beforeManifestHash = (Get-FileHash -LiteralPath (Join-Path $kit "manifest.json") -Algorithm SHA256).Hash
  $payloadBuildScript = Join-Path $payload "scripts/build-region-details.ps1"
  $beforePayloadHash = (Get-FileHash -LiteralPath $payloadBuildScript -Algorithm SHA256).Hash
  Write-FixtureFile (Join-Path $fixtureRoot "scripts/build-region-details.ps1") "new-source-that-must-not-be-copied"
  $rejected = $false
  try { & (Join-Path $fixtureRoot "scripts/refresh-offline-kit.ps1") -KitDirectory $kit -SkipDockerImages | Out-Null }
  catch { $rejected = $_.Exception.Message -match "Cannot skip Docker image refresh" }
  Assert-KitTest $rejected "Refresh upgraded an old image inventory while skipping Docker images."
  Assert-KitTest ((Get-FileHash -LiteralPath $infoPath -Algorithm SHA256).Hash -eq $beforeInfoHash) "Rejected refresh changed kit metadata."
  Assert-KitTest ((Get-FileHash -LiteralPath (Join-Path $kit "manifest.json") -Algorithm SHA256).Hash -eq $beforeManifestHash) "Rejected refresh changed the kit manifest."
  Assert-KitTest ((Get-FileHash -LiteralPath $payloadBuildScript -Algorithm SHA256).Hash -eq $beforePayloadHash) "Rejected refresh copied new project files."

  $info.schemaVersion = 5
  Write-FixtureFile $infoPath ($info | ConvertTo-Json -Depth 8)
  Write-KitManifest $kit
  $rejected = $false
  try { & $verify -KitDirectory $kit | Out-Null }
  catch { $rejected = $_.Exception.Message -match "Docker image inventory is incomplete" }
  Assert-KitTest $rejected "Schema 5 accepted a hash-consistent archive with obsolete image metadata."

  $approvedImages = @($contract.images.PSObject.Properties | ForEach-Object {
    if ($_.Name -eq "nominatim") { ([string]$_.Value).Split('@')[1] }
    elseif ($_.Name -eq "osmCarto") { "mirror.example/osm-carto@$(([string]$_.Value).Split('@')[1])" }
    else { [string]$_.Value }
  })
  Assert-KitTest (@(Get-TerraSysOfflineKitMissingImages -Contract $contract -Images $approvedImages).Count -eq 0) "Approved digest aliases failed the shared image inventory check."
  $info.dockerImages = $approvedImages
  Write-FixtureFile $infoPath ($info | ConvertTo-Json -Depth 8)
  Write-KitManifest $kit
  $result = & $verify -KitDirectory $kit
  Assert-KitTest ($result.ProjectComplete -and $result.RebuildReady) "A complete project and approved image inventory were not marked rebuild-ready."

  Remove-Item -LiteralPath $archive -Force
  Write-KitManifest $kit
  $rejected = $false
  try { & $verify -KitDirectory $kit | Out-Null }
  catch { $rejected = $_.Exception.Message -match "missing Docker image archive" }
  Assert-KitTest $rejected "Complete image metadata without an archive was accepted."
  Write-FixtureFile $archive "old-image-archive-fixture"
  Write-KitManifest $kit
  $beforeArchiveHash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash
  & (Join-Path $fixtureRoot "scripts/refresh-offline-kit.ps1") -KitDirectory $kit -SkipDockerImages | Out-Null
  $result = & $verify -KitDirectory $kit
  Assert-KitTest $result.RebuildReady "Skipping an already complete image inventory broke readiness."
  Assert-KitTest ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -eq $beforeArchiveHash) "SkipDockerImages changed the existing archive."

  $manifestHash = (Get-FileHash -LiteralPath (Join-Path $kit 'manifest.json')).Hash
  $refresh = Join-Path $fixtureRoot 'scripts/refresh-offline-kit.ps1'
  Remove-Item -LiteralPath $dump
  $rejected = $false
  try { & $refresh -KitDirectory $kit -SkipDockerImages | Out-Null }
  catch { $rejected = $_.Exception.Message -match 'missing.*terrasys.dump' }
  Assert-KitTest $rejected 'Refresh blessed a missing dump.'
  Assert-KitTest ((Get-FileHash -LiteralPath (Join-Path $kit 'manifest.json')).Hash -eq $manifestHash) 'Failed refresh replaced the old manifest.'
  Write-FixtureFile $dump 'database'
  Write-FixtureFile $photo 'tampered photo'
  Write-KitManifest $kit
  $rejected = $false
  try { & $verify -KitDirectory $kit -NoReceipt | Out-Null }
  catch { $rejected = $_.Exception.Message -match 'Personal backup entry' }
  Assert-KitTest $rejected 'Outer rehash hid corrupt personal media.'
  Write-FixtureFile $photo 'original photo'
  Write-KitManifest $kit
  & $verify -KitDirectory $kit | Out-Null
  $manifestHash = (Get-FileHash -LiteralPath (Join-Path $kit 'manifest.json')).Hash
  $receiptHash = (Get-FileHash -LiteralPath (Join-Path $kit 'verification.json')).Hash
  function docker {
    $global:LASTEXITCODE = 0
    if ($args[0] -eq 'image') { return ('sha256:' + ('1' * 64)) }
    throw 'Injected export failure'
  }
  $rejected = $false
  try { & $refresh -KitDirectory $kit | Out-Null } catch { $rejected = $_.Exception.Message -match 'Injected export failure' }
  Assert-KitTest $rejected 'Expected image export failure.'
  Assert-KitTest ((Get-FileHash -LiteralPath (Join-Path $kit 'manifest.json')).Hash -eq $manifestHash) 'Failed refresh overwrote the active manifest.'
  Assert-KitTest ((Get-FileHash -LiteralPath (Join-Path $kit 'verification.json')).Hash -eq $receiptHash) 'Failed candidate invalidated the healthy receipt.'
  $extra = Join-Path $kit 'private-note.txt'
  Write-FixtureFile $extra 'keep me'
  $rejected = $false
  try { & $refresh -KitDirectory $kit -SkipDockerImages | Out-Null } catch { $rejected = $_.Exception.Message -match 'Unlisted file' }
  Assert-KitTest ($rejected -and (Test-Path -LiteralPath $extra)) 'Refresh discarded a file outside the original manifest.'
  Remove-Item -LiteralPath $extra
  $cycleBackup = Join-Path $fixtureRoot 'offline-kit/.refresh-old-test-kit'
  if ([IO.Path]::GetDirectoryName($kit) -ne (Join-Path $fixtureRoot 'offline-kit') -or
      [IO.Path]::GetDirectoryName($cycleBackup) -ne (Join-Path $fixtureRoot 'offline-kit')) { throw 'Unsafe simulated interruption path.' }
  [IO.Directory]::Move($kit, $cycleBackup)
  & $refresh -KitDirectory $kit -SkipDockerImages | Out-Null
  Assert-KitTest ((Test-Path -LiteralPath $dump) -and -not (Test-Path -LiteralPath $cycleBackup)) 'Retry failed to recover interrupted publication.'
  $lightKit = Join-Path $fixtureRoot 'offline-kit/test-kit-newer'
  Copy-Item -LiteralPath $kit -Destination $lightKit -Recurse
  Remove-Item -LiteralPath (Join-Path $lightKit 'docker/terrasys-images.tar')
  $info.includesDockerImages = $false
  Write-FixtureFile (Join-Path $lightKit 'kit-info.json') ($info | ConvertTo-Json -Depth 8)
  Write-KitManifest $lightKit
  $check = & $verify -KitDirectory $lightKit
  Assert-KitTest (-not $check.RebuildReady) 'Expected a data-only snapshot.'
  & (Join-Path $fixtureRoot 'scripts/prune-offline-kits.ps1') -Keep 1
  Assert-KitTest ((Test-Path -LiteralPath $archive) -and (Test-Path -LiteralPath $lightKit)) 'A data-only kit displaced the sole complete kit.'

  # Check the actual import and identity checks against a cold simulated engine.
  $calls = [Collections.Generic.List[string]]::new()
  $fixtureId = 'sha256:' + ('a' * 64)
  $wrongId = 'sha256:' + ('b' * 64)
  $ids = [ordered]@{}
  foreach ($reference in $approvedImages) { $ids[$reference] = $fixtureId }
  $info.includesDockerImages = $true
  $info | Add-Member -NotePropertyName dockerImageIds -NotePropertyValue ([pscustomobject]$ids) -Force
  $mode = 'warm'
  function docker {
    $global:LASTEXITCODE = 0
    if ($args[0] -ne '--context' -or $args[1] -ne 'disposable') { throw 'Unexpected Docker context.' }
    $calls.Add($args -join ' ')
    if ($args[2] -eq 'image' -and $args[3] -eq 'ls') {
      if ($mode -eq 'warm') { return $fixtureId }
      return
    }
    if ($args[2] -eq 'load') {
      if ($args[-1] -ne $archive) { throw 'Incorrect input archive.' }
      if ($mode -eq 'broken') { $global:LASTEXITCODE = 1 }
      return
    }
    if ($args[3] -eq 'inspect') {
      if ($mode -eq 'mismatch') { return $wrongId }
      return $fixtureId
    }
    throw 'Unexpected Docker operation.'
  }
  $contextArgs = @('--context', 'disposable')
  $parameters = @{ Kit = $kit; Info = $info; Verification = $result; ContextArgs = $contextArgs }
  $rejected = $false
  try { Initialize-TerraSysRecoveryImages -Kit $lightKit -Info $info -Verification $check | Out-Null }
  catch { $rejected = $_.Exception.Message -match 'rebuild-ready' }
  Assert-KitTest ($rejected -and $calls.Count -eq 0) 'A data-only kit entered a full drill.'
  $null = Initialize-TerraSysRecoveryImages -Kit $lightKit -Info $info -Verification $check -DataOnly
  Assert-KitTest ($calls.Count -eq 0) 'Data-only mode loaded an archive.'
  foreach ($mode in @('warm', 'broken', 'mismatch')) {
    $calls.Clear()
    $rejected = $false
    try { Initialize-TerraSysRecoveryImages @parameters | Out-Null }
    catch { $rejected = $_.Exception.Message -match 'empty Docker engine|Loading the archived|wrong identity' }
    Assert-KitTest $rejected "Unexpected success in $mode recovery drill."
    if ($mode -eq 'warm') { Assert-KitTest ($calls.Count -eq 1) 'Warm daemon was modified.' }
  }
  $calls.Clear()
  $mode = 'cold'
  $loaded = Initialize-TerraSysRecoveryImages @parameters
  Assert-KitTest ($calls[1] -like '* load --input *' -and $loaded.api -eq $fixtureId) 'Archive was not loaded before inspecting images.'
  Assert-KitTest ($calls.Count -eq 2 + $approvedImages.Count) 'Missing identity check for an archive dependency.'
  $mode = 'mismatch'
  $rejected = $false
  try { Assert-TerraSysRecoveryContainer -Name 'fixture-api' -ExpectedId $loaded.api -ContextArgs $contextArgs }
  catch { $rejected = $_.Exception.Message -match 'did not start from its archived image' }
  Assert-KitTest $rejected 'A container from the wrong image passed the recovery drill.'

  $restored = Join-Path $testRoot "restored"
  & (Join-Path $fixtureRoot "scripts/restore-offline-kit.ps1") -KitDirectory $kit -TargetDirectory $restored -SkipImageLoad -PrepareOnly | Out-Null
  foreach ($relative in @("terrasys.sh", "config/planetiler/poi-details.yml", "config/planetiler/world-overview.yml")) {
    Assert-KitTest (Test-Path -LiteralPath (Join-Path $restored $relative) -PathType Leaf) "Empty-directory restore omitted $relative"
  }
  Write-Host "Offline-kit reliability tests passed ($assertions assertions)."
}
finally {
  $resolvedTestRoot = [IO.Path]::GetFullPath($testRoot)
  $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]@('\', '/')) + [IO.Path]::DirectorySeparatorChar
  if (-not $resolvedTestRoot.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase) -or
      [IO.Path]::GetFileName($resolvedTestRoot) -notlike "terrasys-kit-test-*") { throw "Unsafe fixture cleanup path." }
  if (Test-Path -LiteralPath $resolvedTestRoot) { Remove-Item -LiteralPath $resolvedTestRoot -Recurse -Force }
}
