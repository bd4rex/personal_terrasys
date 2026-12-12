param(
  [switch]$NoBuild,
  [IO.FileStream]$RecoveryLease,
  [string]$RecoveryKit,
  [object]$RecoveryFiles
)

$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'recovery-checks.ps1')
$offlinePath = Join-Path $root 'data/restore-recovery/offline.json'
$serviceLock = $null
if ($RecoveryLease) {
  Assert-TerraSysRecoveryLease $root $RecoveryLease
  $recovery = Get-Content -Encoding UTF8 -Raw -LiteralPath $offlinePath | ConvertFrom-Json
  $NoBuild = $true
}
else { $serviceLock = Enter-TerraSysServiceStart $root }
try {
. (Join-Path $PSScriptRoot 'shared-index-support.ps1')
. (Join-Path $PSScriptRoot 'catalog-utils.ps1')
Repair-TerraSysMapActivations -ProductRoot (Join-Path $root 'products/tiles/pmtiles')
$services = Join-Path $root "services"
$envFile = Join-Path $services ".env"
$isWindowsHost = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT

function New-LocalSecret {
  $bytes = New-Object byte[] 32
  $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
  try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
  return [Convert]::ToBase64String($bytes).Replace("+", "_").Replace("/", "-").TrimEnd("=")
}

function Test-DockerEngine {
  $previousPreference = $ErrorActionPreference
  try {
    $ErrorActionPreference = "Continue"
    & docker info *> $null
    return $LASTEXITCODE -eq 0
  }
  catch {
    return $false
  }
  finally {
    $ErrorActionPreference = $previousPreference
  }
}

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
  throw "Docker was not found on PATH. Install Docker Engine or Docker Desktop, then run this script again."
}

function Test-LocalDockerImage {
  param([Parameter(Mandatory = $true)][string]$Image)

  $previousPreference = $ErrorActionPreference
  try {
    $ErrorActionPreference = "SilentlyContinue"
    docker image inspect $Image *> $null
    return $LASTEXITCODE -eq 0
  }
  catch {
    return $false
  }
  finally {
    $ErrorActionPreference = $previousPreference
  }
}

function Set-PublicBindTreeReadable {
  param([Parameter(Mandatory = $true)][string]$Path)

  if ($isWindowsHost) { return }
  if (-not (Get-Command find -ErrorAction SilentlyContinue) -or
      -not (Get-Command chmod -ErrorAction SilentlyContinue)) {
    throw "The Linux 'find' and 'chmod' commands are required to normalize public bind mounts."
  }
  $numericUid = ((& id -u) -join "").Trim()
  if ($LASTEXITCODE -ne 0 -or $numericUid -notmatch '^\d+$') {
    throw "Could not determine the Linux UID for public bind-mount permissions."
  }
  & find $Path -xdev -user $numericUid -exec chmod "u=rwX,go=rX" -- "{}" "+"
  if ($LASTEXITCODE -ne 0) { throw "Could not normalize public bind-mount permissions: $Path" }

  $unreadable = New-Object System.Collections.Generic.List[string]
  $publicItems = @(
    Get-Item -LiteralPath $Path
    Get-ChildItem -LiteralPath $Path -Force -Recurse
  )
  foreach ($item in $publicItems) {
    $mode = [IO.File]::GetUnixFileMode($item.FullName)
    $required = if ($item.PSIsContainer) {
      [IO.UnixFileMode]::OtherRead -bor [IO.UnixFileMode]::OtherExecute
    }
    else { [IO.UnixFileMode]::OtherRead }
    if (([int]$mode -band [int]$required) -ne [int]$required) {
      $unreadable.Add($item.FullName)
      if ($unreadable.Count -ge 5) { break }
    }
  }
  if ($unreadable.Count) {
    throw "Public bind mount contains files the container cannot read: $($unreadable -join ', ')"
  }
}

if (-not (Test-DockerEngine)) {
  if (-not $isWindowsHost) {
    throw "Docker Engine is not running or the current user cannot access it. Start docker.service and verify Docker-group membership."
  }
  $dockerDesktop = @(
    "C:\Program Files\Docker\Docker\Docker Desktop.exe",
    (Join-Path $env:LOCALAPPDATA "Docker\Docker Desktop.exe")
  ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
  if (-not $dockerDesktop) {
    throw "Docker Desktop is installed but its engine is not running. Start it, then run this script again."
  }
  Write-Host "Starting Docker Desktop..."
  Start-Process -FilePath $dockerDesktop -WindowStyle Hidden
  $dockerReady = $false
  for ($attempt = 0; $attempt -lt 90; $attempt++) {
    if (Test-DockerEngine) { $dockerReady = $true; break }
    Start-Sleep -Seconds 2
  }
  if (-not $dockerReady) { throw "Docker Desktop did not become ready within 180 seconds." }
}

Repair-TerraSysIndexSwitch -Root $root
if (Test-Path -LiteralPath (Join-Path $root 'data/maintenance/osm-carto-switch.json')) {
  . (Join-Path $PSScriptRoot 'carto-switch.ps1')
  Repair-TerraSysCartoSwitch -Root $root
}
if (-not (Test-Path $envFile)) {
  "POSTGRES_PASSWORD=$(New-LocalSecret)" | Set-Content -Encoding ASCII $envFile
}
if (-not (Get-Content $envFile | Where-Object { $_ -match '^NOMINATIM_PASSWORD=' } | Select-Object -First 1)) {
  Add-Content -Encoding ASCII -LiteralPath $envFile -Value "NOMINATIM_PASSWORD=$(New-LocalSecret)"
}
if (-not $isWindowsHost) {
  if (-not (Get-Command id -ErrorAction SilentlyContinue)) {
    throw "The Linux 'id' command was not found."
  }
  foreach ($identity in @(
    @{ Name = "TERRASYS_API_UID"; Argument = "-u" },
    @{ Name = "TERRASYS_API_GID"; Argument = "-g" }
  )) {
    if (-not (Get-Content $envFile | Where-Object { $_ -match "^$($identity.Name)=" } | Select-Object -First 1)) {
      $numericId = ((& id $identity.Argument) -join "").Trim()
      if ($LASTEXITCODE -ne 0 -or $numericId -notmatch '^\d+$') {
        throw "Could not determine the Linux identity for $($identity.Name)."
      }
      Add-Content -Encoding ASCII -LiteralPath $envFile -Value "$($identity.Name)=$numericId"
    }
  }
}

$passwordLine = Get-Content $envFile | Where-Object { $_ -match '^POSTGRES_PASSWORD=' } | Select-Object -First 1
if (-not $passwordLine) { throw "POSTGRES_PASSWORD is missing from services/.env" }
$password = $passwordLine.Substring("POSTGRES_PASSWORD=".Length)
if ($password.Length -lt 20) { throw "POSTGRES_PASSWORD must contain at least 20 characters." }
$sqlPassword = $password.Replace("'", "''")
$nominatimPasswordLine = Get-Content $envFile | Where-Object { $_ -match '^NOMINATIM_PASSWORD=' } | Select-Object -First 1
if (-not $nominatimPasswordLine -or $nominatimPasswordLine.Substring("NOMINATIM_PASSWORD=".Length).Length -lt 20) {
  throw "NOMINATIM_PASSWORD must contain at least 20 characters."
}

$osmCartoDigest = "sha256:b6a79da39b6d0758368f7c62d22e49dd3ec59e78b194a5ef9dee2723b1f3fa79"
$osmCartoImageLine = Get-Content $envFile | Where-Object { $_ -match '^OSM_CARTO_IMAGE=' } | Select-Object -First 1
if ($osmCartoImageLine) {
  $osmCartoImage = ([string]$osmCartoImageLine).Substring("OSM_CARTO_IMAGE=".Length).Trim()
  if (-not $osmCartoImage.EndsWith("@$osmCartoDigest", [StringComparison]::OrdinalIgnoreCase)) {
    throw "OSM_CARTO_IMAGE must be pinned to the approved digest $osmCartoDigest."
  }
}
else {
  $osmCartoManifestPath = Join-Path $root "products\osm-carto\osm-carto.manifest.json"
  if (Test-Path -LiteralPath $osmCartoManifestPath -PathType Leaf) {
    $osmCartoManifest = Get-Content -Encoding UTF8 -Raw -LiteralPath $osmCartoManifestPath | ConvertFrom-Json
    $osmCartoImage = if ($osmCartoManifest.renderer.runtimeImage) {
      [string]$osmCartoManifest.renderer.runtimeImage
    }
    else { [string]$osmCartoManifest.renderer.image }
    if ($osmCartoImage -and $osmCartoImage.EndsWith("@$osmCartoDigest", [StringComparison]::OrdinalIgnoreCase)) {
      Add-Content -Encoding ASCII -LiteralPath $envFile -Value "OSM_CARTO_IMAGE=$osmCartoImage"
    }
  }
}

$nominatimDigest = "sha256:7923a8e67197fc6d4f4ecb7c0e8bbedffeddcfdf4519596fe946e46a28f5a9f8"
$nominatimPrimaryImage = "mediagis/nominatim@$nominatimDigest"
$nominatimFallbackImage = "docker.1ms.run/mediagis/nominatim@$nominatimDigest"
$nominatimImageLine = Get-Content $envFile | Where-Object { $_ -match '^NOMINATIM_IMAGE=' } | Select-Object -First 1
if ($nominatimImageLine) {
  $nominatimImage = ([string]$nominatimImageLine).Substring("NOMINATIM_IMAGE=".Length).Trim()
  if (-not ($nominatimImage.Equals($nominatimDigest, [StringComparison]::OrdinalIgnoreCase) -or
      $nominatimImage.EndsWith("@$nominatimDigest", [StringComparison]::OrdinalIgnoreCase))) {
    throw "NOMINATIM_IMAGE must be pinned to the approved digest $nominatimDigest."
  }
}
else {
  if (Test-LocalDockerImage $nominatimPrimaryImage) {
    # Compose's default reference is already available locally.
  }
  elseif (Test-LocalDockerImage $nominatimFallbackImage) {
    Add-Content -Encoding ASCII -LiteralPath $envFile -Value "NOMINATIM_IMAGE=$nominatimFallbackImage"
  }
  elseif (Test-LocalDockerImage $nominatimDigest) {
    # docker save/load preserves content but may omit repository digests. The
    # immutable image ID remains safe to use and prevents an unnecessary pull.
    Add-Content -Encoding ASCII -LiteralPath $envFile -Value "NOMINATIM_IMAGE=$nominatimDigest"
  }
}

$valhallaPathLine = Get-Content $envFile | Where-Object { $_ -match '^VALHALLA_DATA_PATH=' } | Select-Object -First 1
$valhallaDataPath = if ($valhallaPathLine) {
  $configuredPath = $valhallaPathLine.Substring("VALHALLA_DATA_PATH=".Length).Trim()
  if ([IO.Path]::IsPathRooted($configuredPath)) {
    [IO.Path]::GetFullPath($configuredPath)
  }
  else {
    [IO.Path]::GetFullPath((Join-Path $services $configuredPath))
  }
}
else {
  Join-Path $root "products\routing\valhalla"
}
$advancedReady = (Test-Path -LiteralPath (Join-Path $root "raw\osm\china\terrasys-core-latest.osm.pbf") -PathType Leaf) -and
  (Test-Path -LiteralPath (Join-Path $valhallaDataPath "terrasys-core-latest.osm.pbf") -PathType Leaf) -and
  (Test-Path -LiteralPath (Join-Path $root "products\encyclopedia\wikipedia_zh_all_mini_2026-05.zim") -PathType Leaf) -and
  (Test-Path -LiteralPath (Join-Path $root "products\encyclopedia\wikivoyage_zh_all_maxi_2026-06.zim") -PathType Leaf)
$initialIndex = Join-Path $root 'data/maintenance/validate-shared-index.json'
if ($advancedReady -and (Test-Path -LiteralPath $initialIndex -PathType Leaf)) {
  $request = Get-Content -Encoding UTF8 -Raw -LiteralPath $initialIndex | ConvertFrom-Json
  if (-not $request.volume) {
    # First preparation uses external volumes, which Compose cannot create.
    foreach ($entry in @(@('NOMINATIM_VOLUME_NAME','services_terrasys_nominatim_data'), @('OSM_CARTO_VOLUME_NAME','terrasys_osm_carto_data'))) {
      $configured = Get-Content -LiteralPath $envFile | Where-Object { $_ -match "^$($entry[0])=" } | Select-Object -First 1
      if (-not $configured -and -not [Environment]::GetEnvironmentVariable($entry[0])) {
        docker volume create $entry[1] | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Cannot prepare external volume $($entry[1])" }
      }
    }
  }
}
$profileArguments = if ($advancedReady) { @("--profile", "advanced") } else { @() }
if ($RecoveryLease -and $advancedReady -ne $recovery.advanced) {
  throw 'Recovered data does not match the expected service profile.'
}

# Every host-side bind target must exist before Docker starts. Otherwise Docker
# creates missing paths as root on Linux, which blocks later non-root data builds.
foreach ($directory in @(
  (Join-Path $root "data\media"),
  (Join-Path $root "data\exports"),
  (Join-Path $root "backups"),
  (Join-Path $root "offline-kit"),
  (Join-Path $root "products\tiles\pmtiles"),
  (Join-Path $root "raw\osm\china"),
  (Join-Path $root "products\elevation"),
  (Join-Path $root "data\terrain-cache"),
  (Join-Path $root "data\maintenance"),
  (Join-Path $root "tmp"),
  $valhallaDataPath,
  (Join-Path $root "products\encyclopedia"),
  (Join-Path $root "products\weather"),
  (Join-Path $root "products\nautical"),
  (Join-Path $root "web\assets\overview"),
  (Join-Path $root "products\osm-carto"),
  (Join-Path $root "data\osm-carto-tiles")
)) {
  New-Item -ItemType Directory -Force -Path $directory | Out-Null
}
foreach ($publicRoot in @(
  (Join-Path $root "web"),
  (Join-Path $root "products\tiles\pmtiles"),
  (Join-Path $root "products\encyclopedia")
)) {
  Set-PublicBindTreeReadable $publicRoot
}

$utf8NoBom = New-Object Text.UTF8Encoding($false)
foreach ($file in @(
  @{ Path = (Join-Path $root "raw\osm\china\china.state.txt"); Content = "" },
  @{ Path = (Join-Path $root "raw\osm\china\terrasys-core.manifest.json"); Content = "{}`n" }
)) {
  if (Test-Path -LiteralPath $file.Path) {
    if (-not (Test-Path -LiteralPath $file.Path -PathType Leaf)) {
      throw "Bind-mounted file path is not a regular file: $($file.Path)"
    }
  }
  else {
    [IO.File]::WriteAllText($file.Path, [string]$file.Content, $utf8NoBom)
  }
}

Push-Location $services
try {
  $noPull = @()
  $databaseContainer = 'terrasys-postgis'
  if ($RecoveryLease) {
    $recovery.envHash = (Get-FileHash -LiteralPath $envFile).Hash
    Write-TerraSysMapJournal $offlinePath $recovery
    $recoveryUrl = Assert-TerraSysRecoveryCompose $root $recovery $password $nominatimPasswordLine.Substring('NOMINATIM_PASSWORD='.Length)
    $noPull = @('--pull','never','--no-build')
  }
  docker compose up -d @noPull postgis | Out-Host
  if ($LASTEXITCODE -ne 0) { throw "Could not start PostGIS." }
  if ($RecoveryLease) {
    # Check the actual container before any SQL, including changes to the role.
    Assert-TerraSysRecoveryVolume 'services_terrasys_postgis_data' $recovery.id
    $dbInfo = docker inspect terrasys-postgis
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect recovery PostGIS.' }
    $dbContainer = (($dbInfo -join '') | ConvertFrom-Json)[0]
    if ([string]$dbContainer.Id -cnotmatch '^[0-9a-f]{64}$' -or $dbContainer.Config.Labels.'terrasys.recovery' -ne $recovery.id) {
      throw 'Unexpected recovery database identity.'
    }
    $databaseContainer = $dbContainer.Id
    $dbMount = @($dbContainer.Mounts | Where-Object { $_.Destination -eq '/var/lib/postgresql/data' })
    if ($dbMount.Count -ne 1 -or $dbMount[0].Name -cne 'services_terrasys_postgis_data' -or $dbContainer.Image -ne $recovery.images.postgis) {
      throw 'Unexpected recovery database mount or image.'
    }
  }
  $ready = $false
  for ($attempt = 0; $attempt -lt 30; $attempt++) {
    # The image's initialization server listens on its Unix socket only. A TCP
    # probe becomes ready after init scripts finish and the final server starts.
    docker exec $databaseContainer pg_isready -h 127.0.0.1 -U gis -d terrasys *> $null
    if ($LASTEXITCODE -eq 0) { $ready = $true; break }
    Start-Sleep -Seconds 1
  }
  if (-not $ready) { throw "PostGIS did not become ready." }

  docker exec $databaseContainer psql -v ON_ERROR_STOP=1 -U gis -d terrasys -c `
    "ALTER ROLE gis PASSWORD '$sqlPassword'" | Out-Host
  if ($LASTEXITCODE -ne 0) { throw "Could not synchronize the PostGIS password." }
  if ($RecoveryLease) {
    $restore = Join-Path $PSScriptRoot 'restore-terrasys.ps1'
    if (-not $recovery.personalRestored) {
      if (Test-Path -LiteralPath (Join-Path $root 'data/restore-recovery/active.json')) {
        & $restore -RecoverInterrupted -RecoveryLease $RecoveryLease
      }
      $backup = Join-Path $root "backups/$($recovery.databaseBackup)"
      & $restore -BackupDirectory $backup -RecoveryLease $RecoveryLease
      # Never import the dump again after a service or optional probe fails.
      $recovery.personalRestored = $true
      Write-TerraSysMapJournal $offlinePath $recovery
    }
    else {
      # The target may have changed while an operator resolved a later failure.
      $null = Assert-TerraSysRestoredMedia -Container $databaseContainer -MediaRoot (Join-Path $root 'data/media')
    }
    Restore-TerraSysRecoveryIndexes -Root $root -Kit $RecoveryKit -Recovery $recovery -Journal $offlinePath
    if ($advancedReady) {
      docker compose --profile advanced up -d @noPull --no-deps nominatim valhalla kiwix osm-carto | Out-Host
      if ($LASTEXITCODE -ne 0) { throw 'Could not start isolated recovery dependencies.' }
      $request = Get-Content -Encoding UTF8 -Raw -LiteralPath $initialIndex | ConvertFrom-Json
      Register-TerraSysSharedIndexes -Root $root -Maintenance (Join-Path $root 'data/maintenance') -Routing $valhallaDataPath `
        -Nominatim terrasys-nominatim -Valhalla terrasys-valhalla -Volume $request.volume -Attempts $request.attempts
    }
  }
  else { & (Join-Path $PSScriptRoot "migrate-terrasys.ps1") }
  if ($RecoveryLease) {
    # Verify immutable map files again at handoff after any long index work.
    $expectedKit = Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $RecoveryKit 'kit-info.json') | ConvertFrom-Json
    if (-not $RecoveryFiles) { throw 'Missing verified recovery manifest.' }
    foreach ($relative in $RecoveryFiles.Keys) {
      if ($relative -notlike 'products/tiles/pmtiles/*') { continue }
      $file = Join-Path $root $relative
      if (-not (Test-Path -LiteralPath $file -PathType Leaf) -or
          (Get-FileHash -LiteralPath $file).Hash -ne $RecoveryFiles[$relative].SHA256) {
        throw "Recovered map changed before publication: $relative"
      }
    }
  }
  if ($NoBuild) {
    if ($RecoveryLease) { $noPull += @('--wait','--wait-timeout','300') }
    docker compose @profileArguments up -d @noPull | Out-Host
  }
  else {
    docker compose @profileArguments up -d --build | Out-Host
  }
  if ($LASTEXITCODE -ne 0) { throw "One or more TerraSys services failed to start." }
  if ($RecoveryLease) {
    # Keep recovery resumable if a published endpoint still fails its checks.
    # The worker starts only after the recovery journal has been released.
    & (Join-Path $PSScriptRoot 'health-check.ps1') -RecoveryInfo $expectedKit -BaseUrl $recoveryUrl | Out-Host
    if ($advancedReady) { Remove-Item -LiteralPath $initialIndex -Force }
    Remove-Item -LiteralPath $offlinePath -Force
  }
}
finally {
  Pop-Location
}

$maintenanceRoot = Join-Path $root "data\maintenance"
if ($advancedReady -and (Test-Path -LiteralPath $initialIndex -PathType Leaf)) {
  $request = Get-Content -Encoding UTF8 -Raw -LiteralPath $initialIndex | ConvertFrom-Json
  Register-TerraSysSharedIndexes -Root $root -Maintenance $maintenanceRoot -Routing $valhallaDataPath `
    -Nominatim terrasys-nominatim -Valhalla terrasys-valhalla -Volume $request.volume -Attempts $request.attempts
  Remove-Item -LiteralPath $initialIndex -Force
}
$workerScript = Join-Path $PSScriptRoot "maintenance-worker.ps1"
$workerStatePath = Join-Path $maintenanceRoot "worker.json"
$stopRequestPath = Join-Path $maintenanceRoot "stop.request"
New-Item -ItemType Directory -Force -Path $maintenanceRoot | Out-Null
if (Test-Path -LiteralPath $stopRequestPath -PathType Leaf) { Remove-Item -LiteralPath $stopRequestPath -Force }
$workerRunning = $false
if (Test-Path -LiteralPath $workerStatePath -PathType Leaf) {
  try {
    $workerState = Get-Content -Encoding UTF8 -Raw -LiteralPath $workerStatePath | ConvertFrom-Json
    $workerPid = [int]$workerState.pid
    $workerCommandLine = $null
    if ($workerPid -gt 0) {
      if ($isWindowsHost) {
        $workerProcess = Get-CimInstance Win32_Process -Filter "ProcessId = $workerPid" -ErrorAction SilentlyContinue
        if ($workerProcess) { $workerCommandLine = [string]$workerProcess.CommandLine }
      }
      else {
        $commandLinePath = "/proc/$workerPid/cmdline"
        if (Test-Path -LiteralPath $commandLinePath -PathType Leaf) {
          $workerCommandLine = [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($commandLinePath)).Replace([char]0, " ")
        }
      }
    }
    $workerRunning = $workerState.status -eq "running" -and
      $workerCommandLine -match [regex]::Escape($workerScript)
  }
  catch { $workerRunning = $false }
}
if (-not $workerRunning) {
  $workerExecutable = if (Get-Command pwsh -ErrorAction SilentlyContinue) { "pwsh" } else { "powershell.exe" }
  $workerArguments = @("-NoLogo", "-NoProfile")
  if ($isWindowsHost) { $workerArguments += @("-ExecutionPolicy", "Bypass") }
  $workerArguments += @("-File", ('"' + $workerScript + '"'))
  $workerStart = @{
    FilePath = $workerExecutable
    ArgumentList = $workerArguments
  }
  if ($isWindowsHost) {
    $workerStart.WindowStyle = "Hidden"
  }
  else {
    $workerStart.RedirectStandardOutput = (Join-Path $maintenanceRoot "worker-console.log")
    $workerStart.RedirectStandardError = (Join-Path $maintenanceRoot "worker-error.log")
  }
  Start-Process @workerStart | Out-Null
}

$httpPortLine = Get-Content $envFile | Where-Object { $_ -match '^TERRASYS_HTTP_PORT=' } | Select-Object -First 1
$httpPort = if ($httpPortLine) { $httpPortLine.Substring("TERRASYS_HTTP_PORT=".Length).Trim() } else { "8080" }
$bindAddressLine = Get-Content $envFile | Where-Object { $_ -match '^TERRASYS_BIND_ADDRESS=' } | Select-Object -First 1
$bindAddress = if ($bindAddressLine) { $bindAddressLine.Substring("TERRASYS_BIND_ADDRESS=".Length).Trim() } else { "0.0.0.0" }
$displayHost = if ($bindAddress -in @("", "0.0.0.0", "::", "[::]")) { "localhost" } else { $bindAddress }

Write-Host ""
Write-Host "TerraSys is starting."
Write-Host "Advanced offline engines: $(if ($advancedReady) { 'enabled' } else { 'not prepared' })"
Write-Host "Maintenance worker: enabled"
if ($RecoveryLease) { Write-Host "Map: $recoveryUrl/" }
else { Write-Host "Map: http://${displayHost}:$httpPort/" }
Write-Host "Health: run ./terrasys.sh health (Linux) or health-check.cmd (Windows)"
}
finally { if ($serviceLock) { $serviceLock.Dispose() } }
