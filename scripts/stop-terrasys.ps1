$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$services = Join-Path $root "services"
. (Join-Path $PSScriptRoot 'recovery-checks.ps1')
$maintenanceRoot = Join-Path $root "data\maintenance"
$stopRequestPath = Join-Path $maintenanceRoot "stop.request"
$workerStatePath = Join-Path $maintenanceRoot "worker.json"

New-Item -ItemType Directory -Force -Path $maintenanceRoot | Out-Null
Set-Content -LiteralPath $stopRequestPath -Value ([DateTimeOffset]::Now.ToString("o")) -Encoding ASCII
for ($attempt = 0; $attempt -lt 10; $attempt++) {
  $workerStopped = $true
  if (Test-Path -LiteralPath $workerStatePath -PathType Leaf) {
    try { $workerStopped = (Get-Content -Raw -LiteralPath $workerStatePath | ConvertFrom-Json).status -ne "running" }
    catch { $workerStopped = $true }
  }
  if ($workerStopped) { break }
  Start-Sleep -Seconds 1
}

if ((Test-Path -LiteralPath (Join-Path $maintenanceRoot 'shared-index-switch.json')) -or
    (Test-Path -LiteralPath (Join-Path $maintenanceRoot 'osm-carto-switch.json'))) {
  throw 'Map service activation is in progress. Retry shutdown after the switch completes.'
}

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
  throw "Docker was not found on PATH. Install Docker Engine or Docker Desktop, then run this script again."
}

# Do not tear down the container pinned to an interrupted personal restore.
$serviceLease = Enter-TerraSysServiceStart $root -ForRestore
try {
  Push-Location $services
  try {
    if (Test-Path -LiteralPath (Join-Path $root 'data/restore-recovery/active.json')) {
      docker compose --profile advanced stop
    }
    else { docker compose down }
    if ($LASTEXITCODE -ne 0) { throw "Could not stop TerraSys services." }
  }
  finally { Pop-Location }
}
finally { $serviceLease.Dispose() }
