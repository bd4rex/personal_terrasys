# RecoveryContext is passed to each Docker invocation. Never switch the user's
# default daemon or remove its images to manufacture an empty cache.
function Initialize-TerraSysRecoveryImages {
  param(
    [string]$Kit,
    [object]$Info,
    [object]$Verification,
    [string[]]$ContextArgs = @(),
    [switch]$DataOnly
  )
  if (-not $DataOnly -and -not $Verification.RebuildReady) {
    throw 'Full recovery requires a verified rebuild-ready kit with Docker images. Use -DataOnly to test data separately.'
  }
  $contract = Get-Content -Raw -LiteralPath (Join-Path $Kit 'payload/TerraSys/config/offline-kit.json') | ConvertFrom-Json
  if ($DataOnly) { return $contract.images }
  $archive = Join-Path $Kit 'docker/terrasys-images.tar'
  if (-not (Test-Path -LiteralPath $archive -PathType Leaf)) { throw 'Docker image archive is missing.' }
  $existing = @(docker @ContextArgs image ls --all --quiet --no-trunc)
  if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect recovery image store.' }
  if ($existing.Count) { throw 'Full recovery needs an empty Docker engine. Specify -RecoveryContext for an isolated engine or use -DataOnly.' }
  docker @ContextArgs load --input $archive | Out-Host
  if ($LASTEXITCODE -ne 0) { throw 'Loading the archived Docker images failed.' }

  $loaded = [ordered]@{}
  foreach ($definition in $contract.images.PSObject.Properties) {
    $reference = [string]$definition.Value
    $digest = if ($reference -match '@(sha256:[a-f0-9]{64})$') { $Matches[1] } else { '' }
    $exported = $Info.dockerImages | Where-Object {
      $_ -ceq $reference -or ($digest -and ($_ -eq $digest -or $_.EndsWith("@$digest")))
    } | Select-Object -First 1
    if (-not $exported) { throw "Missing archived image reference: $reference" }
    $expected = ''
    if ($Info.PSObject.Properties['dockerImageIds'] -and $Info.dockerImageIds) {
      $expected = [string]$Info.dockerImageIds.PSObject.Properties[$exported].Value
      if ($expected -notmatch '^sha256:[a-f0-9]{64}$') { throw "Invalid archived image ID for $exported." }
    }
    # Some engines drop repository digests on load. For those untagged images
    # use the config ID captured from the pinned reference at export time.
    $lookup = if ($digest -and $expected) { $expected } else { $exported }
    $actual = docker @ContextArgs image inspect --format '{{.Id}}' $lookup
    if ($LASTEXITCODE -ne 0 -or -not $actual -or $actual -notmatch '^sha256:[a-f0-9]{64}$' -or
        ($expected -and $expected -ne $actual)) {
      throw "Loaded image is missing or has the wrong identity: $exported"
    }
    $loaded[$definition.Name] = [string]$actual
  }
  return [pscustomobject]$loaded
}

function Assert-TerraSysRecoveryContainer {
  param([string]$Name, [string]$ExpectedId, [string[]]$ContextArgs = @())
  $actual = docker @ContextArgs container inspect --format '{{.Image}}' $Name
  if ($LASTEXITCODE -ne 0 -or -not $actual -or $actual -ne $ExpectedId) {
    throw "Recovery container did not start from its archived image: $Name"
  }
}
