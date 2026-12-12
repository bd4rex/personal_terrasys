param(
  [switch]$Plan,
  [switch]$ConfirmRebuild,
  [int]$ValhallaTimeoutMinutes = 360,
  [int]$NominatimTimeoutMinutes = 1440,
  [ValidateRange(2, 8)][int]$BuildCpus = 3,
  [ValidateRange(4, 10)][int]$BuildMemoryGB = 5,
  [string]$MaintenanceJobId = "",
  [string]$ResumeCandidateId = ""
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot "catalog-utils.ps1")
. (Join-Path $PSScriptRoot "shared-index-support.ps1")
. (Join-Path $PSScriptRoot "recovery-checks.ps1")
$switchJournal = Join-Path $root "data/maintenance/shared-index-switch.json"
$services = Join-Path $root "services"
$compose = Join-Path $services "docker-compose.yml"
$envFile = Join-Path $services ".env"
if ($ResumeCandidateId -and $ResumeCandidateId -notmatch '^\d{8}-\d{6}$') {
  throw "ResumeCandidateId must use yyyyMMdd-HHmmss format."
}
$timestamp = if ($ResumeCandidateId) { $ResumeCandidateId } else { Get-Date -Format "yyyyMMdd-HHmmss" }
$audit = Join-Path $root "runtime\index-rebuild\$timestamp"
$capabilityRoot = Join-Path $audit 'source'
$publishedCore = Join-Path $root 'raw/osm/china'
$candidateRecord = Join-Path $audit 'candidate.json'
$capabilitySource = Join-Path $capabilityRoot "terrasys-core-latest.osm.pbf"
$capabilityManifestPath = Join-Path $capabilityRoot "terrasys-core.manifest.json"
$elevationRoot = Join-Path $root "products\elevation"
$routingVersions = Join-Path $root "products\routing\versions"
$candidateRouting = Join-Path $audit "candidate-valhalla"
$candidateRoutingFinal = Join-Path $routingVersions $timestamp
$statePath = Join-Path $root "data\maintenance\shared-index-state.json"
$candidateNominatimVolume = "terrasys_nominatim_candidate_$timestamp"
$candidateNominatimContainer = "terrasys-nominatim-candidate-$timestamp"
$candidateValhallaContainer = "terrasys-valhalla-candidate-$timestamp"
$nominatimImageDigest = "sha256:7923a8e67197fc6d4f4ecb7c0e8bbedffeddcfdf4519596fe946e46a28f5a9f8"
$nominatimImage = "mediagis/nominatim@$nominatimImageDigest"
$valhallaImage = "ghcr.io/valhalla/valhalla-scripted@sha256:3d7a08f7e78b356ee873b61711b743ad81bcc114b0ca5731217da8bba6ba39d1"
$utf8 = New-Object Text.UTF8Encoding($false)
$report = [ordered]@{
  schemaVersion = 2
  strategy = "blue-green"
  mapAvailableDuringBuild = $true
  startedAt = [DateTimeOffset]::Now.ToString("o")
  success = $false
  switched = $false
  error = $null
  resumed = [bool]$ResumeCandidateId
}
$previousNominatimVolume = $null
$previousRoutingPath = $null
$routingPromoted = $false

function Assert-NativeSuccess([string]$Operation) {
  if ($LASTEXITCODE -ne 0) { throw "$Operation failed with exit code $LASTEXITCODE." }
}

function Read-DotEnv {
  $values = @{}
  if (-not (Test-Path -LiteralPath $envFile -PathType Leaf)) { return $values }
  foreach ($line in Get-Content -LiteralPath $envFile) {
    if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { $values[$matches[1]] = $matches[2] }
  }
  return $values
}

function Invoke-Compose([string[]]$Arguments, [string]$Operation) {
  Push-Location $services
  try {
    $files = @('-f', $compose)
    $override = Join-Path $services 'docker-compose.override.yml'
    if (Test-Path -LiteralPath $override) { $files += @('-f', $override) }
    & docker compose --env-file $envFile @files --profile advanced @Arguments
    Assert-NativeSuccess $Operation
  }
  finally { Pop-Location }
}

function Get-ActiveMount([string]$Container, [string]$Destination, [string]$Property) {
  $inspect = (docker inspect $Container | ConvertFrom-Json)[0]
  Assert-NativeSuccess "Inspecting $Container"
  $mounts = @($inspect.Mounts | Where-Object { $_.Destination -eq $Destination })
  if ($mounts.Count -ne 1 -or -not $mounts[0].$Property) { throw "$Container does not mount $Destination." }
  if ($Property -eq 'Source') { return Resolve-TerraSysDockerHostPath $mounts[0].Source }
  return [string]$mounts[0].$Property
}

function New-CapabilitySourceLink([string]$Destination) {
  if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Force }
  try {
    New-Item -ItemType HardLink -Path $Destination -Target $capabilitySource -ErrorAction Stop | Out-Null
    Write-Host "Linked the Valhalla source to the shared capability PBF without duplicating its bytes."
  }
  catch {
    Write-Warning "A hard link could not be created; falling back to a full source copy: $($_.Exception.Message)"
    Copy-Item -LiteralPath $capabilitySource -Destination $Destination -Force
  }
}

function Wait-ContainerEndpoint([string]$Container, [string]$Url, [int]$TimeoutMinutes, [string]$Label) {
  $attempts = [math]::Max(1, $TimeoutMinutes * 6)
  for ($attempt = 0; $attempt -lt $attempts; $attempt++) {
    $state = ((docker inspect --format '{{.State.Status}}' $Container 2>$null) -join "").Trim()
    if ($state -eq "exited" -or $state -eq "dead") { throw "$Label candidate exited before validation." }
    $savedErrorAction = $ErrorActionPreference
    $ErrorActionPreference = "SilentlyContinue"
    docker exec $Container curl -fsS --max-time 8 $Url *> $null
    $probeExitCode = $LASTEXITCODE
    $ErrorActionPreference = $savedErrorAction
    if ($probeExitCode -eq 0) { return }
    if ($attempt -gt 0 -and $attempt % 6 -eq 0) {
      Write-Host "$Label candidate is still building; the active map remains available."
      $savedLogErrorAction = $ErrorActionPreference
      $ErrorActionPreference = "Continue"
      $recentLogs = @(docker logs --since 70s --tail 12 $Container 2>&1)
      $ErrorActionPreference = $savedLogErrorAction
      $recentLogs | ForEach-Object { Write-Host "$_" }
    }
    Start-Sleep -Seconds 10
  }
  throw "$Label candidate did not become ready within $TimeoutMinutes minutes."
}

function Wait-Healthy([string]$Container, [int]$TimeoutMinutes) {
  $attempts = [math]::Max(1, $TimeoutMinutes * 6)
  for ($attempt = 0; $attempt -lt $attempts; $attempt++) {
    $state = ((docker inspect --format '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}' $Container 2>$null) -join "").Trim()
    if ($state -eq "running|healthy") { return }
    if ($state -like "exited|*" -or $state -like "dead|*") { throw "$Container exited while activating the candidate." }
    Start-Sleep -Seconds 10
  }
  throw "$Container did not become healthy within $TimeoutMinutes minutes."
}

function Remove-CandidateContainers {
  foreach ($container in @($candidateNominatimContainer, $candidateValhallaContainer)) {
    $savedErrorAction = $ErrorActionPreference
    $ErrorActionPreference = "SilentlyContinue"
    docker container inspect $container *> $null
    $exists = $LASTEXITCODE -eq 0
    if ($exists) { docker rm -f $container *> $null }
    $ErrorActionPreference = $savedErrorAction
  }
}

function Restore-ActivePointers {
  if (-not $previousNominatimVolume -or -not $previousRoutingPath) { return }
  Set-TerraSysIndexPointers $envFile $previousNominatimVolume $previousRoutingPath
  Invoke-Compose @("up", "-d", "--force-recreate", "nominatim", "valhalla") "Restoring the previous shared indexes"
  Wait-Healthy "terrasys-nominatim" 20
  Wait-Healthy "terrasys-valhalla" 20
  Invoke-Compose @("up", "-d", "--force-recreate", "api") "Refreshing the API after rollback"
  Wait-Healthy "terrasys-api" 10
  Invoke-Compose @("up", "-d", "--force-recreate", "web") "Refreshing the web entry after rollback"
  Wait-Healthy "terrasys-web" 5
}

$configuredImages = Read-DotEnv
if ($configuredImages.ContainsKey("NOMINATIM_IMAGE") -and $configuredImages.NOMINATIM_IMAGE) {
  $nominatimImage = [string]$configuredImages.NOMINATIM_IMAGE
}
if (-not ($nominatimImage.Equals($nominatimImageDigest, [StringComparison]::OrdinalIgnoreCase) -or
    $nominatimImage.EndsWith("@$nominatimImageDigest", [StringComparison]::OrdinalIgnoreCase))) {
  throw "NOMINATIM_IMAGE must be pinned to the approved digest $nominatimImageDigest."
}

if ($Plan) {
  [pscustomobject]@{
    Action = "Build isolated search and routing candidates, validate, then switch"
    Availability = "The current map, search and routing services stay online during the build"
    CandidateMemoryLimit = "${BuildMemoryGB}GB"
    CandidateCpuLimit = $BuildCpus
    CapabilitySource = $capabilitySource
    Command = "D:\TerraSys\rebuild-shared-indexes.cmd -ConfirmRebuild"
  } | Format-List
  exit 0
}
if (-not $ConfirmRebuild) { throw "Re-run with -ConfirmRebuild after reviewing -Plan output." }
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw "Docker is required." }
docker info *> $null
Assert-NativeSuccess "Checking Docker"

if (Test-Path -LiteralPath (Join-Path $root 'data/restore-recovery/image-ids.json') -PathType Leaf) {
  . (Join-Path $PSScriptRoot 'offline-kit-support.ps1')
  $nominatimImage = Resolve-TerraSysLocalImage $root $nominatimImage
  $valhallaImage = Resolve-TerraSysLocalImage $root $valhallaImage
}

if ($env:NOMINATIM_VOLUME_NAME -or $env:VALHALLA_DATA_PATH) { throw 'Remove process overrides for shared index mounts before switching.' }
$indexMaintenance = Split-Path -Parent $statePath
New-Item -ItemType Directory -Force -Path $indexMaintenance | Out-Null
$buildLock = [IO.File]::Open((Join-Path $indexMaintenance 'shared-index-build.lock'), 'OpenOrCreate','ReadWrite','None')
try {
$guard = Enter-TerraSysServiceStart -Root $root
try { Repair-TerraSysIndexSwitch -Root $root -ReconcileServices }
finally { $guard.Dispose() }
if (-not $ResumeCandidateId -and (Test-Path -LiteralPath $audit)) { throw 'Candidate ID collision. Retry with a new timestamp.' }
New-Item -ItemType Directory -Force -Path $audit, $routingVersions, (Split-Path -Parent $statePath) | Out-Null
if ($MaintenanceJobId) { [IO.File]::WriteAllText((Join-Path $audit "maintenance-job-id.txt"), $MaintenanceJobId, $utf8) }

try {
  $previousNominatimVolume = Get-ActiveMount "terrasys-nominatim" "/var/lib/postgresql/16/main" "Name"
  $previousRoutingPath = Get-ActiveMount "terrasys-valhalla" "/custom_files" "Source"
  if (-not $previousNominatimVolume -or -not $previousRoutingPath) { throw "The active index pointers could not be identified." }
  if (Test-Path -LiteralPath $statePath -PathType Leaf) {
    $recorded = Get-Content -Encoding UTF8 -Raw -LiteralPath $statePath | ConvertFrom-Json
    if ($recorded.active -and ($recorded.active.nominatimVolume -cne $previousNominatimVolume -or
        -not (Test-TerraSysDockerHostPath $recorded.active.valhallaPath $previousRoutingPath))) {
      throw 'The active shared index mounts differ from the recorded installation.'
    }
  }
  $report.previous = [ordered]@{ nominatimVolume = $previousNominatimVolume; valhallaPath = $previousRoutingPath }
  $previousManifestHash = (Get-FileHash -LiteralPath (Join-Path $publishedCore 'terrasys-core.manifest.json')).Hash

  $guard = $null
  $switchRecord = $null
  if (Test-Path -LiteralPath $candidateRoutingFinal) {
    if (-not $ResumeCandidateId -or (Test-Path -LiteralPath $candidateRouting) -or $previousRoutingPath -eq $candidateRoutingFinal -or
        $previousNominatimVolume -eq $candidateNominatimVolume) { throw 'This index version is already published or in use.' }
    $null = Assert-TerraSysCandidateIdentity $root $audit $candidateRoutingFinal $candidateNominatimVolume
    Move-Item -LiteralPath $candidateRoutingFinal -Destination $candidateRouting
  }

  if ($ResumeCandidateId) {
    Write-Host "Resuming completed shared-index candidates from $ResumeCandidateId..."
    $candidateCapabilityManifest = Assert-TerraSysCandidateIdentity $root $audit $candidateRouting $candidateNominatimVolume
    $validationPoints = @(Get-TerraSysIndexProbes $root $candidateCapabilityManifest.inputs)
    Remove-CandidateContainers

    $resumeValhallaArgs = @(
      "run", "-d", "--name", $candidateValhallaContainer,
      "--label", "terrasys.role=shared-index-candidate", "--label", "terrasys.maintenance-job=$MaintenanceJobId",
      "--memory", "4g", "--memory-swap", "5g", "--cpus", ([string][math]::Min(3, $BuildCpus)),
      "-e", "use_tiles_ignore_pbf=True", "-e", "force_rebuild=False", "-e", "build_elevation=True",
      "-e", "build_admins=True", "-e", "build_time_zones=True", "-e", "build_tar=True",
      "-e", "server_threads=3", "-e", "use_default_speeds_config=True", "-e", "TZ=Asia/Shanghai",
      "-v", "${candidateRouting}:/custom_files", "-v", "${elevationRoot}:/custom_files/elevation_data", $valhallaImage
    )
    & docker @resumeValhallaArgs | Out-Null
    Assert-NativeSuccess "Starting the resumable Valhalla candidate"
    Wait-ContainerEndpoint $candidateValhallaContainer "http://127.0.0.1:8002/status" 20 "Valhalla"
    $validatedPoints = @(Test-TerraSysRouteProbes $candidateValhallaContainer $validationPoints)
    docker stop -t 30 $candidateValhallaContainer | Out-Null
    Assert-NativeSuccess "Stopping the resumable Valhalla candidate"

    $dotenv = Read-DotEnv
    if (-not $dotenv.ContainsKey("NOMINATIM_PASSWORD") -or -not $dotenv.NOMINATIM_PASSWORD) { throw "NOMINATIM_PASSWORD is missing from services/.env." }
    $resumeNominatimArgs = @(
      "run", "-d", "--name", $candidateNominatimContainer,
      "--label", "terrasys.role=shared-index-candidate", "--label", "terrasys.maintenance-job=$MaintenanceJobId",
      "--memory", "${BuildMemoryGB}g", "--memory-swap", "$($BuildMemoryGB + 1)g", "--cpus", ([string]$BuildCpus), "--shm-size", "1g",
      "-e", "PBF_PATH=/data/terrasys-core-latest.osm.pbf", "-e", "UPDATE_MODE=none", "-e", "FREEZE=true",
      "-e", "IMPORT_STYLE=extratags", "-e", "IMPORT_WIKIPEDIA=false", "-e", "THREADS=3", "-e", "GUNICORN_WORKERS=2",
      "-e", "NOMINATIM_PASSWORD=$($dotenv.NOMINATIM_PASSWORD)", "-e", "TZ=Asia/Shanghai",
      "-v", "${candidateNominatimVolume}:/var/lib/postgresql/16/main", "-v", "${capabilityRoot}:/data:ro", $nominatimImage
    )
    & docker @resumeNominatimArgs | Out-Null
    Assert-NativeSuccess "Starting the resumable Nominatim candidate"
    Wait-ContainerEndpoint $candidateNominatimContainer "http://127.0.0.1:8080/status" 20 "Nominatim"
  }
  else {
  Write-Host "Building a shared source snapshot; active services remain online..."
  & (Join-Path $PSScriptRoot "build-capability-source.ps1") -CandidateId $timestamp
  if (-not (Test-Path -LiteralPath $capabilitySource -PathType Leaf)) { throw "The shared source snapshot was not created." }
  $candidateCapabilityManifest = Get-Content -Encoding UTF8 -Raw -LiteralPath $capabilityManifestPath | ConvertFrom-Json
  Assert-TerraSysIndexInputs $root $candidateCapabilityManifest
  $validationPoints = @(Get-TerraSysIndexProbes $root $candidateCapabilityManifest.inputs)
  $token = [guid]::NewGuid().ToString('N')
  $manifestDigest = (Get-FileHash -LiteralPath $capabilityManifestPath).Hash

  Write-Host "Building Valhalla candidate in isolation; active routing remains online..."
  & (Join-Path $PSScriptRoot "sync-elevation.ps1")
  New-Item -ItemType Directory -Force -Path $candidateRouting | Out-Null
  New-CapabilitySourceLink (Join-Path $candidateRouting "terrasys-core-latest.osm.pbf")
  $valhallaArgs = @(
    "run", "-d", "--name", $candidateValhallaContainer,
    "--label", "terrasys.role=shared-index-candidate",
    "--label", "terrasys.maintenance-job=$MaintenanceJobId",
    "--memory", "4g", "--memory-swap", "5g", "--cpus", ([string][math]::Min(3, $BuildCpus)),
    "-e", "use_tiles_ignore_pbf=False", "-e", "force_rebuild=True", "-e", "build_elevation=True",
    "-e", "build_admins=True", "-e", "build_time_zones=True", "-e", "build_tar=True",
    "-e", "server_threads=3", "-e", "use_default_speeds_config=True", "-e", "TZ=Asia/Shanghai",
    "-v", "${candidateRouting}:/custom_files", "-v", "${elevationRoot}:/custom_files/elevation_data", $valhallaImage
  )
  & docker @valhallaArgs | Out-Null
  Assert-NativeSuccess "Starting the Valhalla candidate"
  Wait-ContainerEndpoint $candidateValhallaContainer "http://127.0.0.1:8002/status" $ValhallaTimeoutMinutes "Valhalla"
  $validatedPoints = @(Test-TerraSysRouteProbes $candidateValhallaContainer $validationPoints)
  if (-not (Test-Path -LiteralPath (Join-Path $candidateRouting "valhalla_tiles.tar") -PathType Leaf)) { throw "Valhalla candidate has no tile archive." }
  docker stop -t 30 $candidateValhallaContainer | Out-Null
  Assert-NativeSuccess "Stopping the validated Valhalla candidate"
  $looseTiles = Join-Path $candidateRouting "valhalla_tiles"
  if (Test-Path -LiteralPath $looseTiles -PathType Container) {
    Remove-Item -LiteralPath $looseTiles -Recurse -Force
    Write-Host "Removed regenerable loose Valhalla tiles; the validated tile archive is retained."
  }

  Write-Host "Building Nominatim candidate in an isolated, resource-limited volume; active search remains online..."
  $dotenv = Read-DotEnv
  if (-not $dotenv.ContainsKey("NOMINATIM_PASSWORD") -or -not $dotenv.NOMINATIM_PASSWORD) { throw "NOMINATIM_PASSWORD is missing from services/.env." }
  & docker volume create --label "terrasys.candidate=$token" --label "terrasys.source=$($candidateCapabilityManifest.product.sha256)" --label "terrasys.role=shared-index-candidate" --label "terrasys.maintenance-job=$MaintenanceJobId" $candidateNominatimVolume | Out-Null
  Assert-NativeSuccess "Creating the Nominatim candidate volume"
  Write-TerraSysMapJournal $candidateRecord @{
    schemaVersion=1; volume=$candidateNominatimVolume; token=$token
    manifestSha256=$manifestDigest; sourceSha256=$candidateCapabilityManifest.product.sha256
    routingSha256=(Get-FileHash -LiteralPath (Join-Path $candidateRouting 'valhalla_tiles.tar')).Hash
  }
  $nominatimArgs = @(
    "run", "-d", "--name", $candidateNominatimContainer,
    "--label", "terrasys.role=shared-index-candidate", "--label", "terrasys.maintenance-job=$MaintenanceJobId",
    "--memory", "${BuildMemoryGB}g", "--memory-swap", "$($BuildMemoryGB + 1)g", "--cpus", ([string]$BuildCpus), "--shm-size", "1g",
    "-e", "PBF_PATH=/data/terrasys-core-latest.osm.pbf", "-e", "UPDATE_MODE=none", "-e", "FREEZE=true",
    "-e", "IMPORT_STYLE=extratags", "-e", "IMPORT_WIKIPEDIA=false", "-e", "THREADS=3", "-e", "GUNICORN_WORKERS=2",
    "-e", "NOMINATIM_PASSWORD=$($dotenv.NOMINATIM_PASSWORD)", "-e", "POSTGRES_SHARED_BUFFERS=1GB",
    "-e", "POSTGRES_MAINTENANCE_WORK_MEM=1GB", "-e", "POSTGRES_AUTOVACUUM_WORK_MEM=256MB",
    "-e", "POSTGRES_WORK_MEM=24MB", "-e", "POSTGRES_EFFECTIVE_CACHE_SIZE=4GB", "-e", "POSTGRES_MAX_WAL_SIZE=2GB",
    "-e", "TZ=Asia/Shanghai", "-v", "${candidateNominatimVolume}:/var/lib/postgresql/16/main",
    "-v", "${capabilityRoot}:/data:ro", $nominatimImage
  )
  & docker @nominatimArgs | Out-Null
  Assert-NativeSuccess "Starting the Nominatim candidate"
  Wait-ContainerEndpoint $candidateNominatimContainer "http://127.0.0.1:8080/status" $NominatimTimeoutMinutes "Nominatim"
  }

  Write-Host "Validating candidate databases before switching..."
  docker exec -u nominatim $candidateNominatimContainer nominatim admin --check-database
  Assert-NativeSuccess "Checking the Nominatim candidate database"
  Assert-TerraSysReverseProbes $candidateNominatimContainer $validatedPoints
  $candidateCapabilityManifest = Assert-TerraSysCandidateIdentity $root $audit $candidateRouting $candidateNominatimVolume
  $guard = Enter-TerraSysServiceStart -Root $root
  if ((Test-Path -LiteralPath $switchJournal) -or
      (Get-FileHash -LiteralPath (Join-Path $publishedCore 'terrasys-core.manifest.json')).Hash -ne $previousManifestHash -or
      (Get-ActiveMount 'terrasys-nominatim' '/var/lib/postgresql/16/main' 'Name') -ne $previousNominatimVolume -or
      -not (Test-TerraSysDockerHostPath $previousRoutingPath (Get-ActiveMount 'terrasys-valhalla' '/custom_files' 'Source'))) {
    throw 'Active indexes changed during the candidate build.'
  }
  Assert-TerraSysIndexInputs $root $candidateCapabilityManifest
  Write-Host "Promoting validated candidates and switching active pointers..."
  docker rm $candidateValhallaContainer | Out-Null
  Assert-NativeSuccess 'Detaching candidate routing directory'
  docker stop --time 120 $candidateNominatimContainer | Out-Null
  Assert-NativeSuccess 'Stopping the validated Nominatim candidate'
  docker rm $candidateNominatimContainer | Out-Null
  Assert-NativeSuccess 'Detaching candidate database'
  Move-Item -LiteralPath $candidateRouting -Destination $candidateRoutingFinal
  $routingPromoted = $true
  $switchId = [guid]::NewGuid().ToString('N')
  $switchRecord = @{
    candidateId = $timestamp
    originalFiles = @(Save-TerraSysPreviousCore $root $audit $switchId)
    schemaVersion = 1; id = $switchId; pid = $PID; jobId = $MaintenanceJobId; previous = $report.previous
    next = @{ nominatimVolume = $candidateNominatimVolume; valhallaPath = $candidateRoutingFinal }
  }
  Write-TerraSysMapJournal $switchJournal $switchRecord
  Set-TerraSysPublishedCore -Root $root -Record $switchRecord
  Set-TerraSysIndexPointers $envFile $candidateNominatimVolume $candidateRoutingFinal
  $switchStarted = Get-Date
  Invoke-Compose @("up", "-d", "--force-recreate", "nominatim", "valhalla") "Activating the validated shared indexes"
  Wait-Healthy "terrasys-nominatim" 20
  Wait-Healthy "terrasys-valhalla" 20
  $liveRouting = Get-ActiveMount 'terrasys-valhalla' '/custom_files' 'Source'
  if (-not (Test-TerraSysDockerHostPath $candidateRoutingFinal $liveRouting) -or
      (Get-ActiveMount 'terrasys-nominatim' '/var/lib/postgresql/16/main' 'Name') -cne $candidateNominatimVolume) {
    throw 'The promoted services do not mount the verified shared indexes.'
  }
  Invoke-Compose @("up", "-d", "--force-recreate", "api") "Refreshing the API index mounts"
  Wait-Healthy "terrasys-api" 10
  Invoke-Compose @("up", "-d", "--force-recreate", "web") "Refreshing the local web entry"
  Wait-Healthy "terrasys-web" 5

  $report.switched = $true
  $report.switchSeconds = [math]::Round(((Get-Date) - $switchStarted).TotalSeconds, 1)
  $report.active = [ordered]@{ nominatimVolume = $candidateNominatimVolume; valhallaPath = $candidateRoutingFinal }
  $state = [ordered]@{
    switchId = $switchId
    jobId = $MaintenanceJobId
    schemaVersion = 1
    strategy = "blue-green"
    status = "active"
    activatedAt = [DateTimeOffset]::Now.ToString("o")
    active = $report.active
    previous = $report.previous
    source = Join-Path $publishedCore 'terrasys-core-latest.osm.pbf'
    probes = $validatedPoints
    sourceSha256 = [string]$candidateCapabilityManifest.product.sha256
    inputs = @($candidateCapabilityManifest.inputs)
    lastBuildMapAvailable = $true
    switchSeconds = $report.switchSeconds
  }
  $scopeLease = Enter-TerraSysMapScope $root
  try {
    Assert-TerraSysIndexInputs $root $candidateCapabilityManifest
    Write-TerraSysMapJournal $statePath $state
    $report.success = $true
  }
  finally { $scopeLease.Dispose() }
  Remove-Item -LiteralPath $switchJournal -Force -ErrorAction SilentlyContinue
  if (-not (Test-Path -LiteralPath $switchJournal)) { Remove-TerraSysCoreSnapshots $root $switchRecord -Committed }
  Write-Host "Candidate indexes are active. The old versions are retained for rollback."
}
catch {
  $report.error = $_.Exception.Message
  Write-Warning "Candidate rebuild failed. Checking previous index pointers."
  Remove-CandidateContainers
  if (-not $report.success -and $routingPromoted -and (Test-Path -LiteralPath $switchJournal)) {
    try {
      Set-TerraSysPublishedCore -Root $root -Record $switchRecord -Rollback
      Restore-ActivePointers
      Remove-Item -LiteralPath $switchJournal -Force
      Remove-TerraSysCoreSnapshots $root $switchRecord
    }
    catch { Write-Warning "Automatic pointer rollback also failed: $($_.Exception.Message)" }
  }
  throw
}
finally {
  if ($guard) { $guard.Dispose() }
  $report.completedAt = [DateTimeOffset]::Now.ToString("o")
  [IO.File]::WriteAllText((Join-Path $audit "report.json"), ($report | ConvertTo-Json -Depth 8), $utf8)
}

if ($report.success) {
  try {
    & (Join-Path $PSScriptRoot "prune-shared-index-versions.ps1") -KeepPrevious 1 -ConfirmPrune -BuildLease $buildLock | Out-Host
  }
  catch {
    Write-Warning "The new indexes are active, but obsolete-version cleanup needs attention: $($_.Exception.Message)"
  }
}
}
finally { $buildLock.Dispose() }
