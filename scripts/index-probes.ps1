function Get-TerraSysSourceLocalities {
  # For a fresh build without weather data, derive towns directly from this
  # region's PBF. No registry access or writes to the archived project.
  param([string]$Root, [string]$Id, [string]$Digest, [string[]]$ContextArgs = @())
  $packPath = Join-Path $Root "products/tiles/pmtiles/$Id.manifest.json"
  if (-not (Test-Path -LiteralPath $packPath -PathType Leaf)) { return }
  $pack = Get-Content -Raw -Encoding UTF8 -LiteralPath $packPath | ConvertFrom-Json
  $path = ([string]$pack.source.file).Replace('\','/')
  if ($path -notmatch '^raw/osm/.+\.pbf$' -or $path.Split('/') -contains '..' -or $pack.source.sha256 -ne $Digest) { return }
  $source = Join-Path $Root $path
  if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { return }
  $command = 'osmium tags-filter /region.osm.pbf n/place=city,town,village -o /tmp/points.osm.pbf && osmium export /tmp/points.osm.pbf -f geojson'
  $raw = docker @ContextArgs run --pull=never --rm --network none -v "${source}:/region.osm.pbf:ro" --entrypoint sh terrasys-osmium:1 -ec $command
  if ($LASTEXITCODE -ne 0 -or -not $raw) { return }
  $places = (($raw -join '') | ConvertFrom-Json).features
  foreach ($kind in @('city','town','village')) {
    foreach ($place in $places | Where-Object { $_.properties.place -eq $kind } | Select-Object -First 8) {
      @{lon=$place.geometry.coordinates[0];lat=$place.geometry.coordinates[1];name=$place.properties.name}
    }
  }
}

# Probe a real locality in the indexed region. A bounding-box midpoint can lie
# outside the extract (notably for coastlines and antimeridian crossings).
function Get-TerraSysIndexProbes {
  param([string]$Root, [object[]]$Inputs, [object[]]$Saved = @(), [string[]]$ContextArgs = @())
  $weatherPath = Join-Path $Root 'products/weather/latest.geojson'
  $features = @()
  if (Test-Path -LiteralPath $weatherPath -PathType Leaf) {
    $features = @((Get-Content -Raw -Encoding UTF8 -LiteralPath $weatherPath | ConvertFrom-Json).features)
  }
  $catalog = Get-TerraSysExpandedCatalog -Root $Root
  $datasets = @{}
  foreach ($item in $catalog.datasets) { $datasets[$item.id] = $item }
  foreach ($entry in $Inputs) {
    $id = [string]$entry.id
    $dataset = $datasets[$id]
    if (-not $dataset -or @($dataset.bounds).Count -ne 4) { throw "Unknown indexed map: $id" }
    $seeds = @($Saved | Where-Object { $_.id -eq $id -and $_.sha256 -eq $entry.sha256 })
    $cache = if ($entry.sha256 -match '^[a-f0-9]{64}$') {
      Join-Path $Root "products/weather/location-cache/$id.$($entry.sha256.Substring(0,12).ToLowerInvariant()).json"
    }
    if ($cache -and (Test-Path -LiteralPath $cache -PathType Leaf)) {
      $towns = Get-Content -Raw -Encoding UTF8 -LiteralPath $cache | ConvertFrom-Json
      foreach ($town in $towns | Sort-Object population -Descending) {
        $seeds += @{lon=$town.longitude;lat=$town.latitude;name=$town.name}
      }
    }
    $b = $dataset.bounds
    foreach ($place in $features | Where-Object { $_.properties.regionId -eq $id -and $_.geometry.type -eq 'Point' }) {
      # Old weather snapshots used a synthetic box center when no city was found.
      if ($place.geometry.coordinates[0] -eq ($b[0]+$b[2])/2 -and $place.geometry.coordinates[1] -eq ($b[1]+$b[3])/2) { continue }
      $seeds += @{lon=$place.geometry.coordinates[0];lat=$place.geometry.coordinates[1];name=$place.properties.name}
    }
    if (-not $seeds.Count) {
      $seeds = @(Get-TerraSysSourceLocalities $Root $id $entry.sha256 $ContextArgs)
    }
    $choices = @()
    foreach ($seed in $seeds) {
      if ($null -eq $seed.lon -or $null -eq $seed.lat) { continue }
      $lon = [double]$seed.lon
      $lat = [double]$seed.lat
      if ($lat -lt $b[1] -or $lat -gt $b[3] -or $lon -lt -180 -or $lon -gt 180) { continue }
      if ($b[0] -le $b[2] -and ($lon -lt $b[0] -or $lon -gt $b[2])) { continue }
      if ($b[0] -gt $b[2] -and $lon -gt $b[2] -and $lon -lt $b[0]) { continue }
      $dx = [math]::Min(0.006, [math]::Abs($b[2]-$b[0])/4)
      $dy = [math]::Min(0.004, [math]::Abs($b[3]-$b[1])/4)
      $endLon = if ($null -ne $seed.endLon) { [double]$seed.endLon } elseif ($lon+$dx -gt $b[2]) { $lon-$dx } else { $lon+$dx }
      $endLat = if ($null -ne $seed.endLat) { [double]$seed.endLat } elseif ($lat+$dy -gt $b[3]) { $lat-$dy } else { $lat+$dy }
      if ([math]::Abs($endLon) -gt 180 -or $endLat -lt $b[1] -or $endLat -gt $b[3]) { continue }
      if ($b[0] -le $b[2] -and ($endLon -lt $b[0] -or $endLon -gt $b[2])) { continue }
      if ($b[0] -gt $b[2] -and $endLon -gt $b[2] -and $endLon -lt $b[0]) { continue }
      $choices += [pscustomobject]@{
        id=$id;sha256=$entry.sha256;lon=$lon;lat=$lat;endLon=$endLon;endLat=$endLat;name=[string]$seed.name
      }
      if ($choices.Count -ge 8) { break }
    }
    if (-not $choices.Count) { throw "No local route sample for $id. Sync regional locations before validation." }
    [pscustomobject]@{id=$id; choices=$choices}
  }
}

function Test-TerraSysRouteProbes {
  param([string]$Container, [object[]]$Regions, [string[]]$ContextArgs = @())
  if (-not $Regions.Count) { throw 'No enabled map available for route validation.' }
  foreach ($region in $Regions) {
    $selected = $null
    foreach ($point in $region.choices) {
      $json = @{locations=@(@{lat=$point.lat;lon=$point.lon},@{lat=$point.endLat;lon=$point.endLon});costing='auto'} | ConvertTo-Json -Compress -Depth 5
      $route = docker @ContextArgs exec $Container curl -fsS --max-time 30 "http://127.0.0.1:8002/route?json=$([uri]::EscapeDataString($json))" 2>$null
      if ($LASTEXITCODE -eq 0 -and $route -and (($route -join '') | ConvertFrom-Json).trip.legs) {
        $selected = $point
        break
      }
    }
    if (-not $selected) { throw "Route probe failed for $($region.id)" }
    $selected
  }
}

function Assert-TerraSysReverseProbes {
  param([string]$Container, [object[]]$Points, [string[]]$ContextArgs = @())
  foreach ($point in $Points) {
    $url = "http://127.0.0.1:8080/reverse?lat=$($point.lat)&lon=$($point.lon)&format=jsonv2"
    $response = docker @ContextArgs exec $Container curl -fsS --max-time 20 $url
    if ($LASTEXITCODE -ne 0 -or -not (($response -join '') | ConvertFrom-Json).display_name) {
      throw "Geocoder probe failed for $($point.id)"
    }
  }
}

function Get-TerraSysElevationProbe([string]$Root) {
  foreach ($file in Get-ChildItem -LiteralPath $Root -Recurse -File -Filter '*.hgt') {
    if ($file.Name -cnotmatch '^([NS])(\d{2})([EW])(\d{3})\.hgt$' -or $file.Length -notin @(2884802,25934402)) { continue }
    $lat = [int]$Matches[2]
    $lon = [int]$Matches[4]
    if ($Matches[1] -eq 'S') { $lat = -$lat }
    if ($Matches[3] -eq 'W') { $lon = -$lon }
    $size = [int][math]::Sqrt($file.Length/2)
    $step = [int](($size-1)/10)
    $stream = [IO.File]::OpenRead($file.FullName)
    try {
      for ($row=$step; $row -lt $size-1; $row+=$step) {
        for ($col=$step; $col -lt $size-1; $col+=$step) {
          $stream.Position = 2*($row*$size+$col)
          if ($stream.ReadByte() -eq 128 -and $stream.ReadByte() -eq 0) { continue }
          return @{lon=$lon+$col/($size-1);lat=$lat+1-$row/($size-1)}
        }
      }
    } finally { $stream.Dispose() }
  }
  throw 'No usable elevation sample in the archived grids.'
}
