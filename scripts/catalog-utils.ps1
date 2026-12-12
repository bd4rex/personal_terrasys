function Resolve-TerraSysCatalogTemplate {
  param([string]$Template, [string]$Id)
  return $Template.Replace("{id}", $Id)
}

function Merge-TerraSysWorldSourceOverrides {
  param(
    [Parameter(Mandatory = $true)]$WorldCatalog,
    [Parameter(Mandatory = $true)][string]$Root
  )

  $overridePath = Join-Path $Root "web\config\world-region-source-overrides.json"
  if (-not (Test-Path -LiteralPath $overridePath -PathType Leaf)) { return $WorldCatalog }
  $overrides = Get-Content -Encoding UTF8 -Raw -LiteralPath $overridePath | ConvertFrom-Json
  if ([int]$overrides.schemaVersion -ne 1 -or -not $overrides.datasets) {
    throw "World source override catalog is invalid."
  }
  $packsById = @{}
  foreach ($pack in @($WorldCatalog.datasets)) { $packsById[[string]$pack.id] = $pack }
  foreach ($property in $overrides.datasets.PSObject.Properties) {
    $pack = $packsById[[string]$property.Name]
    if (-not $pack) { throw "World source override references an unknown map pack: $($property.Name)" }
    foreach ($field in $property.Value.PSObject.Properties) {
      if ($pack.PSObject.Properties.Name -contains $field.Name) {
        $pack.($field.Name) = $field.Value
      }
      else {
        $pack | Add-Member -NotePropertyName $field.Name -NotePropertyValue $field.Value
      }
    }
  }
  return $WorldCatalog
}

function Get-TerraSysExpandedCatalog {
  param([Parameter(Mandatory = $true)][string]$Root)

  $mapCatalogPath = Join-Path $Root "web\config\map-catalog.json"
  $regionCatalogPath = Join-Path $Root "web\config\region-catalog.json"
  $worldCatalogPath = Join-Path $Root "web\config\world-region-catalog.json"
  $mapCatalog = Get-Content -Encoding UTF8 -Raw -LiteralPath $mapCatalogPath | ConvertFrom-Json
  $regionCatalog = Get-Content -Encoding UTF8 -Raw -LiteralPath $regionCatalogPath | ConvertFrom-Json
  $worldCatalog = Get-Content -Encoding UTF8 -Raw -LiteralPath $worldCatalogPath | ConvertFrom-Json
  $worldCatalog = Merge-TerraSysWorldSourceOverrides -WorldCatalog $worldCatalog -Root $Root
  $profiles = @{}
  foreach ($property in $regionCatalog.sourceProfiles.PSObject.Properties) {
    $profiles[$property.Name] = $property.Value
  }
  $groups = @{}
  foreach ($group in @($regionCatalog.groups)) { $groups[[string]$group.id] = $group }

  $datasets = New-Object System.Collections.Generic.List[object]
  if (@($mapCatalog.datasets).Count -ne 0) { throw "Combination datasets are not supported in map-catalog.json." }

  foreach ($unit in @($regionCatalog.datasets)) {
    $id = [string]$unit.id
    $profile = $profiles[[string]$unit.sourceProfileId]
    if (-not $profile) { throw "Region $id references an unknown source profile." }
    $group = $groups[[string]$unit.groupId]
    if (-not $group) { throw "Region $id references an unknown group." }
    $profileSourceFile = $profile.PSObject.Properties["sourceFile"]
    $sourceFile = if ($profileSourceFile -and $profileSourceFile.Value) {
      [string]$profileSourceFile.Value
    }
    else {
      Resolve-TerraSysCatalogTemplate ([string]$regionCatalog.defaults.sourceFileTemplate) $id
    }
    $profilePolygonUrl = $profile.PSObject.Properties["polygonUrl"]
    $polygonUrl = if ($profilePolygonUrl -and $profilePolygonUrl.Value) {
      [string]$profilePolygonUrl.Value
    }
    else {
      Resolve-TerraSysCatalogTemplate ([string]$regionCatalog.defaults.polygonUrlTemplate) $id
    }
    [void]$datasets.Add([pscustomobject][ordered]@{
      id = $id
      kind = "province"
      deprecated = $false
      countryId = [string]$regionCatalog.countryId
      name = [string]$unit.name
      shortName = [string]$unit.shortName
      abbreviation = [string]$unit.abbreviation
      administrativeType = [string]$unit.administrativeType
      groupId = [string]$unit.groupId
      groupName = [string]$group.name
      groupOrder = [int]$group.order
      order = [int]$unit.order
      description = "$($group.name) · 省级独立离线资源"
      url = Resolve-TerraSysCatalogTemplate ([string]$regionCatalog.defaults.urlTemplate) $id
      manifestUrl = Resolve-TerraSysCatalogTemplate ([string]$regionCatalog.defaults.manifestUrlTemplate) $id
      sourceFile = $sourceFile
      sourceProfileId = [string]$unit.sourceProfileId
      sourceProfile = $profile
      sourceSizeMiB = [double]$unit.sourceSizeMiB
      estimatedInstallGiB = @($unit.estimatedInstallGiB)
      estimatedTemporaryGiB = [double]$unit.estimatedTemporaryGiB
      estimatedBuildMinutes = @($unit.estimatedBuildMinutes)
      members = @([pscustomobject][ordered]@{ id = $id; name = [string]$unit.shortName; polygonUrl = $polygonUrl })
      bounds = @($unit.bounds)
      views = @([pscustomobject][ordered]@{ id = "all"; label = [string]$unit.shortName; bounds = @(@([double]$unit.bounds[0], [double]$unit.bounds[1]), @([double]$unit.bounds[2], [double]$unit.bounds[3])) })
    })
  }

  foreach ($worldPack in @($worldCatalog.datasets)) {
    if (-not $worldPack.id -or -not $worldPack.sourceProfile.snapshotUrl) {
      throw "World region catalog contains an invalid map pack."
    }
    [void]$datasets.Add($worldPack)
  }

  return [pscustomobject][ordered]@{
    schemaVersion = 3
    version = "$($mapCatalog.version)+$($regionCatalog.version)+$($worldCatalog.version)"
    activeDataset = [string]$mapCatalog.activeDataset
    datasets = $datasets.ToArray()
    limits = $mapCatalog.limits
    regionCatalog = $regionCatalog
  }
}
