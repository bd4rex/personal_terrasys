param([Parameter(Mandatory = $true)][string]$Fixture)
$ErrorActionPreference = 'Stop'
$maintenanceRoot = $Fixture
$jobsRoot = Join-Path $Fixture 'jobs'
$logsRoot = Join-Path $Fixture 'logs'
$workerPath = Join-Path $Fixture 'worker.json'
$inventoryRevisionPath = Join-Path $Fixture 'revision.json'
$stopPath = Join-Path $Fixture 'stop.request'
$utf8 = [Text.UTF8Encoding]::new($false)
New-Item -ItemType Directory -Path $logsRoot -Force | Out-Null
$tokens = $null
$errors = $null
$worker = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/maintenance-worker.ps1'
$ast = [Management.Automation.Language.Parser]::ParseFile($worker, [ref]$tokens, [ref]$errors)
$definitions = $ast.EndBlock.Statements | Where-Object {
  $_ -is [Management.Automation.Language.FunctionDefinitionAst]
} | ForEach-Object { $_.Extent.Text }
# Dot-source only the definitions from a real file to retain $PSScriptRoot.
$functions = Join-Path $Fixture 'worker-functions.ps1'
[IO.File]::WriteAllLines($functions, [string[]]$definitions, $utf8)
. $functions
function Start-Process {
  [IO.File]::WriteAllText((Join-Path $Fixture 'launched'), 'unexpected')
  throw 'A cancelled job was launched'
}
function Get-JobCommand {
  param($Job)
  if ($Job.id -eq 'queue-fixture') { throw 'A cancelled job was claimed' }
  # Simulate a cancellation after the running record was published.
  [IO.File]::WriteAllText((Join-Path $jobsRoot 'claimed.cancel'), '')
  return [pscustomobject]@{Script=$worker; Parameters=@{}}
}
$selected = Read-JsonFile (Join-Path $Fixture 'selected.fixture')
$path = Join-Path $jobsRoot 'queue-fixture.json'
Invoke-MaintenanceJob -JobFile (Get-Item -LiteralPath $path) -Job $selected
$after = Read-JsonFile $path
if ($after.status -ne 'cancelled' -or $after.attempts -ne 0) { throw 'A queue selection overrode an accepted cancel' }
$claim = Read-JsonFile (Join-Path $Fixture 'selected.fixture')
$claim.id = 'claimed'
$path = Join-Path $jobsRoot 'claimed.json'
Write-JsonFile $path $claim
Invoke-MaintenanceJob -JobFile (Get-Item -LiteralPath $path) -Job $claim
$after = Read-JsonFile $path
if ($after.status -ne 'cancelled') { throw "Cancellation while preparing command was lost: $($after.message)" }
