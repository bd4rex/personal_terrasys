# RecoveryContext is passed to each Docker invocation. Never switch the user's
# default daemon or remove its images to manufacture an empty cache.
function Initialize-TerraSysRecoveryImages {
  param(
    [string]$Kit,
    [object]$Info,
    [object]$Verification,
    [string[]]$ContextArgs = @(),
    [switch]$DataOnly,
    [switch]$Restore,
    [switch]$SkipImageLoad
  )
  if (-not $DataOnly -and -not ($Restore -and $SkipImageLoad) -and -not $Verification.RebuildReady) {
    throw 'Full recovery requires a verified rebuild-ready kit with Docker images. Use -DataOnly to test data separately.'
  }
  $contract = Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $Kit 'payload/TerraSys/config/offline-kit.json') | ConvertFrom-Json
  if ($DataOnly) { return $contract.images }
  if (-not $Restore) {
    $existing = @(docker @ContextArgs image ls --all --quiet --no-trunc)
    if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect recovery image store.' }
    if ($existing.Count) { throw 'Full recovery needs an empty Docker engine. Specify -RecoveryContext for an isolated engine or use -DataOnly.' }
  }
  if (-not $SkipImageLoad) {
    $archive = Join-Path $Kit 'docker/terrasys-images.tar'
    if (-not (Test-Path -LiteralPath $archive -PathType Leaf)) { throw 'Docker image archive is missing.' }
    docker @ContextArgs load --input $archive | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'Loading the archived Docker images failed.' }
  }

  $loaded = [ordered]@{}
  foreach ($definition in $contract.images.PSObject.Properties) {
    $reference = [string]$definition.Value
    $digest = if ($reference -match '@(sha256:[a-f0-9]{64})$') { $Matches[1] } else { '' }
    $exported = $Info.dockerImages | Where-Object {
      $_ -ceq $reference -or ($digest -and ($_ -eq $digest -or $_.EndsWith("@$digest")))
    } | Select-Object -First 1
    if (-not $exported -and $Restore -and $SkipImageLoad) { $exported = $reference }
    if (-not $exported) { throw "Missing archived image reference: $reference" }
    $expected = ''
    if ($Info.PSObject.Properties['dockerImageIds'] -and $Info.dockerImageIds) {
      $expected = [string]$Info.dockerImageIds.PSObject.Properties[$exported].Value
      if ($expected -notmatch '^sha256:[a-f0-9]{64}$') { throw "Invalid archived image ID for $exported." }
    }
    # Some engines drop repository digests on load. For those untagged images
    # use the config ID captured from the pinned reference at export time.
    $lookup = if ($expected) { $expected } else { $exported }
    $actual = docker @ContextArgs image inspect --format '{{.Id}}' $lookup
    if ($LASTEXITCODE -ne 0 -or -not $actual -or $actual -notmatch '^sha256:[a-f0-9]{64}$' -or
        ($expected -and $expected -ne $actual)) {
      throw "Loaded image is missing or has the wrong identity: $exported"
    }
    $loaded[$definition.Name] = [string]$actual
  }
  return [pscustomobject]$loaded
}

function Set-TerraSysRecoveryImages {
  # An ID can run directly in Docker. Compose also needs a valid named image
  # to avoid treating the ID as a registry name or attempting a remote pull.
  param([string]$Root, [object]$Images, [string]$RecoveryId)
  $aliases = [ordered]@{}
  foreach ($key in @('postgis','martin','api','nginx','osmCarto','nominatim','valhalla','kiwix')) {
    $id = [string]$Images.$key
    if ($id -notmatch '^sha256:[a-f0-9]{64}$') { throw "Missing verified local image ID for $key" }
    $service = switch ($key) { 'nginx' { 'web' } 'osmCarto' { 'osm-carto' } default { $key } }
    $reference = "terrasys-recovery/${service}:$($id.Substring(7))"
    docker image tag $id $reference
    if ($LASTEXITCODE -ne 0) { throw "Could not tag verified local image for $service." }
    $aliases[$service] = @{ image=$reference; pull_policy='never'; labels=@{'terrasys.recovery'=$RecoveryId} }
  }
  $override = @{
    services = $aliases
    volumes = @{ terrasys_postgis_data = @{labels=@{'terrasys.recovery'=$RecoveryId}} }
  }
  # Compose automatically reads this file alongside docker-compose.yml.
  Write-TerraSysMapJournal (Join-Path $Root 'services/docker-compose.override.yml') $override
}

function Assert-TerraSysRecoveryContainer {
  param([string]$Name, [string]$ExpectedId, [string[]]$ContextArgs = @())
  $actual = docker @ContextArgs container inspect --format '{{.Image}}' $Name
  if ($LASTEXITCODE -ne 0 -or -not $actual -or $actual -ne $ExpectedId) {
    throw "Recovery container did not start from its archived image: $Name"
  }
}
