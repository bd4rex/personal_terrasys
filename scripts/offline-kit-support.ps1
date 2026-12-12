function Get-TerraSysOfflineKitContract {
  param([Parameter(Mandatory = $true)][string]$Root)
  $contract = Get-Content -Raw -LiteralPath (Join-Path $Root "config/offline-kit.json") | ConvertFrom-Json
  if ([int]$contract.schemaVersion -ne 1) { throw "Unsupported offline-kit contract." }
  return $contract
}

function Resolve-TerraSysLocalImage {
  param([string]$Root, [string]$Reference)
  if ($Reference -notmatch '(?:^|@)(sha256:[a-f0-9]{64})$') { return $Reference }
  $digest = $Matches[1]
  $path = Join-Path $Root 'data/restore-recovery/image-ids.json'
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $Reference }
  $mapping = Get-Content -Raw -Encoding UTF8 -LiteralPath $path | ConvertFrom-Json
  if ($mapping.schemaVersion -ne 1 -or -not $mapping.images) { throw 'Invalid recovered image mapping.' }
  $record = $mapping.images.PSObject.Properties[$digest]
  if (-not $record) { return $Reference } # A later release may have a different pin.
  $id = [string]$record.Value
  if ($id -notmatch '^sha256:[a-f0-9]{64}$') { throw "Invalid local image identity for $Reference." }
  $actual = docker image inspect --format '{{.Id}}' $id
  if ($LASTEXITCODE -ne 0 -or $actual -ne $id) { throw "Missing or changed recovered image for $Reference." }
  return $id
}

function Get-TerraSysToolImage {
  param([Parameter(Mandatory = $true)][string]$Root, [Parameter(Mandatory = $true)][string]$Name)
  $contract = Get-TerraSysOfflineKitContract -Root $Root
  $property = $contract.images.PSObject.Properties[$Name]
  if (-not $property -or -not [string]$property.Value) { throw "Unknown offline image: $Name" }
  return Resolve-TerraSysLocalImage -Root $Root -Reference ([string]$property.Value)
}

function Get-TerraSysOfflineKitMissingImages {
  param(
    [Parameter(Mandatory = $true)][object]$Contract,
    [AllowEmptyCollection()][string[]]$Images = @()
  )
  foreach ($property in $Contract.images.PSObject.Properties) {
    $required = [string]$property.Value
    $digest = if ($required -match '@(sha256:[a-fA-F0-9]{64})$') { $Matches[1] } else { $null }
    $found = $false
    foreach ($image in $Images) {
      $candidate = ([string]$image).Trim()
      if ($candidate.Equals($required, [StringComparison]::Ordinal) -or
          ($digest -and ($candidate.Equals($digest, [StringComparison]::OrdinalIgnoreCase) -or
            $candidate.EndsWith("@$digest", [StringComparison]::OrdinalIgnoreCase)))) {
        $found = $true
        break
      }
    }
    if (-not $found) { Write-Output $required }
  }
}

function Get-TerraSysOfflineKitImages {
  param([Parameter(Mandatory = $true)][string]$Root)
  $contract = Get-TerraSysOfflineKitContract -Root $Root
  $overrides = @{}
  $envPath = Join-Path $Root "services/.env"
  if (Test-Path -LiteralPath $envPath -PathType Leaf) {
    foreach ($line in Get-Content -LiteralPath $envPath) {
      if ($line -match '^(OSM_CARTO_IMAGE|NOMINATIM_IMAGE)=(.+)$') { $overrides[$Matches[1]] = $Matches[2].Trim() }
    }
  }
  foreach ($property in $contract.images.PSObject.Properties) {
    $reference = [string]$property.Value
    $key = switch ($property.Name) { "osmCarto" { "OSM_CARTO_IMAGE" } "nominatim" { "NOMINATIM_IMAGE" } default { "" } }
    if ($key -and $overrides.ContainsKey($key)) {
      $candidate = [string]$overrides[$key]
      $digest = $reference.Substring($reference.IndexOf('@') + 1)
      if (-not ($candidate.Equals($digest, [StringComparison]::OrdinalIgnoreCase) -or
          $candidate.EndsWith("@$digest", [StringComparison]::OrdinalIgnoreCase))) {
        throw "$key must reference the approved digest $digest."
      }
      $reference = $candidate
    }
    Write-Output $reference
  }
}

function Get-TerraSysOfflineImageIds {
  param([Parameter(Mandatory = $true)][string]$Root, [Parameter(Mandatory = $true)][string[]]$Images)
  $identities = [ordered]@{}
  foreach ($image in $Images) {
    $reference = Resolve-TerraSysLocalImage -Root $Root -Reference $image
    $identity = docker image inspect --format '{{.Id}}' $reference
    if ($LASTEXITCODE -ne 0 -or $identity -notmatch '^sha256:[0-9a-f]{64}$') {
      throw "Cannot resolve the local Docker image ID for $image."
    }
    $identities[$image] = [string]$identity
  }
  return $identities
}

function Copy-TerraSysOfflineProject {
  param([Parameter(Mandatory = $true)][string]$Root, [Parameter(Mandatory = $true)][string]$Destination)
  $contract = Get-TerraSysOfflineKitContract -Root $Root
  $files = [System.Collections.Generic.List[object]]::new()
  foreach ($directory in $contract.projectDirectories) {
    $source = Join-Path $Root $directory
    if (-not (Test-Path -LiteralPath $source -PathType Container)) { throw "Required project directory is missing: $directory" }
    foreach ($file in Get-ChildItem -LiteralPath $source -Recurse -File -Force) {
      if ($file.Name -match '^(docker-)?compose\.override\.ya?ml$' -or $file.Name -eq ".env" -or $file.Name -like ".env.*.tmp" -or $file.Extension -eq ".pyc" -or $file.FullName -match '[\\/]__pycache__[\\/]') { continue }
      $relative = Join-Path $directory $file.FullName.Substring($source.Length + 1)
      $files.Add([pscustomobject]@{ Source = $file.FullName; Relative = $relative })
    }
  }
  foreach ($name in $contract.rootFiles) {
    $source = Join-Path $Root $name
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Required project file is missing: $name" }
    $files.Add([pscustomobject]@{ Source = $source; Relative = $name })
  }
  foreach ($file in Get-ChildItem -LiteralPath $Root -File -Filter "*.cmd") {
    $files.Add([pscustomobject]@{ Source = $file.FullName; Relative = $file.Name })
  }
  foreach ($file in $files) {
    $target = Join-Path $Destination $file.Relative
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
    Copy-Item -LiteralPath $file.Source -Destination $target -Force
  }
  foreach ($relative in $contract.requiredFiles) {
    if (-not (Test-Path -LiteralPath (Join-Path $Destination $relative) -PathType Leaf)) {
      throw "Required offline project file was not copied: $relative"
    }
  }
}

function Export-TerraSysDatabaseVolume {
  param([string]$Container, [string]$Volume, [string]$Directory, [string]$Archive,
    [string]$Image = 'postgis/postgis@sha256:1d95a92144c40198b46908fd92ac365e85d35eaf31bfc36f06c2c09a090c0538')
  function Get-SnapshotContainerState {
    $state = docker inspect --format '{{json .State}}' $Container
    if ($LASTEXITCODE -ne 0 -or -not $state) { throw "Cannot inspect $Container for snapshot." }
    return ($state -join '') | ConvertFrom-Json
  }
  $before = Get-SnapshotContainerState
  if ($before.Status -notin @('running', 'exited') -or $before.Paused) { throw "Cannot snapshot $Container in state $($before.Status)." }
  $stopped = $false
  try {
    if ($before.Running) {
      docker stop --time 120 $Container | Out-Null
      if ($LASTEXITCODE -ne 0) { throw "Could not stop $Container. Snapshot aborted." }
      $stopped = $true
    }
    $after = Get-SnapshotContainerState
    if ($after.Running -or $after.Status -ne 'exited' -or $after.ExitCode -in @(137, 139) -or $after.OOMKilled) {
      throw "$Container did not stop cleanly. Snapshot aborted."
    }
    docker run --rm -v "${Volume}:/source:ro" -v "${Directory}:/backup" `
      $Image `
      tar -C /source -czf "/backup/$Archive" .
    if ($LASTEXITCODE -ne 0) { throw "Archiving $Container failed." }
    $final = Get-SnapshotContainerState
    if ($final.Running -or $final.FinishedAt -ne $after.FinishedAt) { throw "$Container restarted during snapshot." }
  }
  finally {
    if ($stopped) {
      docker start $Container | Out-Null
      if ($LASTEXITCODE -ne 0) { throw "Could not restart $Container after snapshot." }
      for ($attempt = 0; $attempt -lt 120; $attempt++) {
        $state = Get-SnapshotContainerState
        if ($state.Running -and (-not $state.PSObject.Properties['Health'] -or $state.Health.Status -eq 'healthy')) { break }
        Start-Sleep -Seconds 5
      }
      if ($attempt -ge 120) { throw "$Container did not recover after snapshot." }
    }
  }
}
