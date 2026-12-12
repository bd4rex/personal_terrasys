[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
$source = Split-Path -Parent $PSScriptRoot
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('terrasys-snapshot-' + [guid]::NewGuid().ToString('N'))
$scriptPath = Join-Path $fixture 'scripts/backup-terrasys.ps1'
$photo = Join-Path $fixture 'data/media/6a/a.jpg'
$points = Join-Path $fixture 'backups'
$copiedDumps = [Collections.Generic.List[string]]::new()
$backupFault = ''
function Get-Date { param($Format) '20261211-000000-1234567' }
function docker {
  $global:LASTEXITCODE = 0
  if ($args -contains 'psql') {
    $sql = $input -join [Environment]::NewLine
    if ($sql -notmatch 'pg_export_snapshot' -or $sql -notmatch 'pg_dump .*--snapshot=' -or $sql -notmatch 'FROM app.media') {
      throw 'The dump and media inventory need the same exported snapshot.'
    }
    if ($backupFault -eq 'bad-query') { $global:LASTEXITCODE = 1; return }
    if ($backupFault -eq 'empty') { return '{"files":[]}' }
    return (@{ counts = @{places=1; tracks=0; media=1; collections=0; referencePlaces=0}; files = @(@{ stored_path = '6a/a.jpg'; byte_size = 5; sha256 = (Get-FileHash -LiteralPath $photo).Hash }) } | ConvertTo-Json -Depth 4)
  }
  if ($args[0] -eq 'cp') {
    $copiedDumps.Add($args[1])
    [IO.File]::WriteAllBytes($args[2], (New-Object byte[] 2048))
    if ($backupFault -eq 'deleted') { Remove-Item -LiteralPath $photo }
    if ($backupFault -eq 'corrupt') { [IO.File]::WriteAllText($photo, 'xxxxx') }
    return
  }
  if ($args -notcontains 'rm') { throw 'Unexpected Docker operation' }
}

try {
  New-Item -ItemType Directory -Force -Path (Split-Path $scriptPath), (Split-Path $photo) | Out-Null
  Copy-Item -LiteralPath (Join-Path $source 'scripts/backup-terrasys.ps1') -Destination $scriptPath
  [IO.File]::WriteAllText($photo, 'photo')
  $first = & $scriptPath -MirrorRoot '' -PassThru
  $second = & $scriptPath -MirrorRoot '' -PassThru
  if ($first.FullName -eq $second.FullName -or $copiedDumps[0] -eq $copiedDumps[1]) { throw 'Same-second backups collided.' }
  foreach ($point in @($first, $second)) {
    $entries = @(Get-Content -Raw -LiteralPath (Join-Path $point.FullName 'manifest.json') | ConvertFrom-Json)
    if ($entries.Count -ne 3 -or $entries.Path -notcontains 'counts.json' -or $entries.Path -notcontains 'media/6a/a.jpg' -or $entries.Path -notcontains 'terrasys.dump') {
      throw 'Unexpected backup inventory.'
    }
    foreach ($entry in $entries) {
      if ($entry.SHA256 -ne (Get-FileHash -LiteralPath (Join-Path $point.FullName $entry.Path)).Hash) { throw 'Published a wrong digest.' }
    }
  }
  foreach ($failure in @('deleted', 'corrupt', 'bad-query', 'busy', 'incomplete-offline')) {
    [IO.File]::WriteAllText($photo, 'photo')
    $backupFault = $failure
    $rejected = $false
    $held = $null
    $offline = Join-Path $fixture 'data/restore-recovery/offline.json'
    if ($failure -eq 'incomplete-offline') { [IO.File]::WriteAllText($offline,'{}') }
    if ($failure -eq 'busy') {
      $held = [IO.File]::Open((Join-Path $fixture 'data/restore-recovery/operation.lock'), 'Open', 'ReadWrite', 'None')
    }
    try { & $scriptPath -MirrorRoot '' -Keep 1 }
    catch { $rejected = $true }
    finally {
      if ($held) { $held.Dispose() }
      if ($failure -eq 'incomplete-offline') { Remove-Item -LiteralPath $offline }
    }
    if (-not $rejected -or @(Get-ChildItem -LiteralPath $points -Force -Directory).Count -ne 2) {
      throw "Failure $failure incorrectly published, pruned, or left partial data."
    }
  }
  $backupFault = 'empty'
  $empty = & $scriptPath -PassThru -Keep 1 -MirrorRoot ''
  if ((Test-Path -LiteralPath (Join-Path $empty.FullName 'media/6a/a.jpg')) -or
      @(Get-ChildItem -LiteralPath $points -Directory -Force).Count -ne 1) { throw 'Empty media snapshot/retention failed.' }
  Write-Host 'Backup snapshot tests passed.'
}
finally {
  $resolved = [IO.Path]::GetFullPath($fixture)
  if ([IO.Path]::GetDirectoryName($resolved) -ne [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char[]]@('\','/')) -or
      [IO.Path]::GetFileName($resolved) -notmatch '^terrasys-snapshot-[a-f0-9]{32}$') { throw 'Unsafe fixture cleanup path.' }
  if (Test-Path -LiteralPath $resolved) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
