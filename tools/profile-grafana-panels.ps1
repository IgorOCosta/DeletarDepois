param(
  [string]$GrafanaUrl = "http://localhost:3000",
  [string]$PrometheusUrl = "http://localhost:9090",
  [string]$Username = "admin",
  [string]$Password = "admin",
  [int]$RangeMinutes = 60,
  [int]$StepSeconds = 60,
  [int]$Top = 30,
  [string]$OutLog = ".\grafana_logs\panel-profiler.log",
  [string]$OutCsv = ".\grafana_logs\panel-profiler.csv",
  [string]$PushgatewayUrl = "http://localhost:9091",
  [string]$PushgatewayJob = "grafana_panel_profiler"
)

$ErrorActionPreference = "Stop"

function New-BasicAuthHeader {
  param([string]$User, [string]$Pass)
  $token = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("${User}:${Pass}"))
  @{ Authorization = "Basic $token" }
}

function ConvertTo-LogfmtValue {
  param($Value)
  if ($null -eq $Value) { return '""' }
  $text = [string]$Value
  $text = $text.Replace("`r", "\r").Replace("`n", "\n")
  if ($text -match '[\s="]' -or $text -eq "") {
    $text = $text.Replace([string][char]92, "\\").Replace([string][char]34, '\"')
    return '"' + $text + '"'
  }
  return $text
}

function Write-LogfmtLine {
  param([hashtable]$Fields, [string]$Path)
  $parts = foreach ($key in $Fields.Keys) {
    "$key=$(ConvertTo-LogfmtValue $Fields[$key])"
  }
  $line = ($parts -join " ") + [Environment]::NewLine
  $bytes = [Text.Encoding]::UTF8.GetBytes($line)
  $stream = [IO.File]::Open($Path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
  try {
    $stream.Write($bytes, 0, $bytes.Length)
  } finally {
    $stream.Dispose()
  }
}

function Get-Panels {
  param($Panels)
  foreach ($panel in @($Panels)) {
    if ($panel.type -eq "row" -and $panel.panels) {
      Get-Panels -Panels $panel.panels
    } elseif ($panel.panels) {
      Get-Panels -Panels $panel.panels
    } else {
      $panel
    }
  }
}

function Get-TemplateValues {
  param($Dashboard)
  $values = @{}
  foreach ($variable in @($Dashboard.templating.list)) {
    $name = $variable.name
    if (-not $name) { continue }

    $value = $null
    if ($variable.current -and $null -ne $variable.current.value) {
      $value = $variable.current.value
    } elseif ($variable.options -and $variable.options.Count -gt 0) {
      $value = $variable.options[0].value
    }

    if ($value -is [array]) {
      $value = ($value | Select-Object -First 1)
    }
    if ($null -ne $value -and [string]$value -ne '$__all') {
      $values[$name] = [string]$value
    }
  }
  return $values
}

function Resolve-QueryVariables {
  param(
    [string]$Query,
    [hashtable]$Values,
    [int]$RangeMinutes,
    [int]$StepSeconds
  )

  $resolved = $Query
  $resolved = $resolved.Replace('$__interval_ms', ([string]($StepSeconds * 1000)))
  $resolved = $resolved.Replace('$__interval', "${StepSeconds}s")
  $resolved = $resolved.Replace('$__rate_interval', "$([Math]::Max($StepSeconds * 4, 60))s")
  $resolved = $resolved.Replace('$__range_ms', ([string]($RangeMinutes * 60 * 1000)))
  $resolved = $resolved.Replace('$__range_s', ([string]($RangeMinutes * 60)))
  $resolved = $resolved.Replace('$__range', "${RangeMinutes}m")

  foreach ($name in $Values.Keys) {
    $plainValue = [string]$Values[$name]
    $resolved = $resolved.Replace('${' + $name + '}', $plainValue)
    $resolved = $resolved.Replace('[[' + $name + ']]', $plainValue)
    $resolved = $resolved.Replace('$' + $name, $plainValue)
  }

  return $resolved
}

function Invoke-PrometheusRangeQuery {
  param(
    [string]$PrometheusUrl,
    [string]$Query,
    [datetime]$Start,
    [datetime]$End,
    [int]$StepSeconds
  )

  $startUnix = [int]([DateTimeOffset]$Start.ToUniversalTime()).ToUnixTimeSeconds()
  $endUnix = [int]([DateTimeOffset]$End.ToUniversalTime()).ToUnixTimeSeconds()
  $encodedQuery = [uri]::EscapeDataString($Query)
  $url = "$PrometheusUrl/api/v1/query_range?query=$encodedQuery&start=$startUnix&end=$endUnix&step=$StepSeconds"

  $sw = [Diagnostics.Stopwatch]::StartNew()
  try {
    $response = Invoke-RestMethod -Uri $url -Method Get -TimeoutSec 120
    $sw.Stop()
    [pscustomobject]@{
      Status = $response.status
      DurationMs = [Math]::Round($sw.Elapsed.TotalMilliseconds, 2)
      Series = @($response.data.result).Count
      Error = ""
    }
  } catch {
    $sw.Stop()
    [pscustomobject]@{
      Status = "error"
      DurationMs = [Math]::Round($sw.Elapsed.TotalMilliseconds, 2)
      Series = 0
      Error = $_.Exception.Message
    }
  }
}

function ConvertTo-PromLabelValue {
  param($Value)
  if ($null -eq $Value) { return "" }
  return ([string]$Value).
    Replace([string][char]92, "\\").
    Replace("`n", "\n").
    Replace("`r", "\r").
    Replace([string][char]34, '\"')
}

function New-PromLabels {
  param([hashtable]$Labels)
  $parts = foreach ($key in ($Labels.Keys | Sort-Object)) {
    $value = ConvertTo-PromLabelValue $Labels[$key]
    "$key=`"$value`""
  }
  return "{" + ($parts -join ",") + "}"
}

function Publish-PanelMetrics {
  param(
    [object[]]$Rows,
    [string]$PushgatewayUrl,
    [string]$Job
  )

  if (-not $PushgatewayUrl) { return }

  $lines = New-Object System.Collections.Generic.List[string]
  $lines.Add("# HELP grafana_panel_query_duration_ms Panel query execution duration measured by the Grafana panel profiler.")
  $lines.Add("# TYPE grafana_panel_query_duration_ms gauge")
  $lines.Add("# HELP grafana_panel_query_success Whether the panel query profiling request succeeded.")
  $lines.Add("# TYPE grafana_panel_query_success gauge")
  $lines.Add("# HELP grafana_panel_query_series Number of series returned by the panel query.")
  $lines.Add("# TYPE grafana_panel_query_series gauge")

  foreach ($row in $Rows) {
    $labels = New-PromLabels @{
      dashboard_uid = $row.dashboard_uid
      dashboard_title = $row.dashboard_title
      folder = $row.folder
      panel_id = $row.panel_id
      panel_title = $row.panel_title
      panel_type = $row.panel_type
      ref_id = $row.ref_id
      datasource_uid = $row.datasource_uid
      status = $row.status
    }

    $duration = ([double]$row.duration_ms).ToString([Globalization.CultureInfo]::InvariantCulture)
    $series = ([double]$row.series).ToString([Globalization.CultureInfo]::InvariantCulture)
    $success = if ($row.status -eq "success") { "1" } else { "0" }

    $lines.Add("grafana_panel_query_duration_ms$labels $duration")
    $lines.Add("grafana_panel_query_success$labels $success")
    $lines.Add("grafana_panel_query_series$labels $series")
  }

  $body = ($lines -join "`n") + "`n"
  $uri = "$PushgatewayUrl/metrics/job/$Job"
  Invoke-RestMethod -Uri $uri -Method Put -Body $body -ContentType "text/plain; version=0.0.4" -TimeoutSec 30 | Out-Null
}

$headers = New-BasicAuthHeader -User $Username -Pass $Password
$search = Invoke-RestMethod -Uri "$GrafanaUrl/api/search?type=dash-db" -Headers $headers -TimeoutSec 30
$end = Get-Date
$start = $end.AddMinutes(-1 * $RangeMinutes)
$rows = New-Object System.Collections.Generic.List[object]

New-Item -ItemType Directory -Force -Path (Split-Path -Parent $OutLog) | Out-Null
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $OutCsv) | Out-Null

foreach ($item in $search) {
  $dashResponse = Invoke-RestMethod -Uri "$GrafanaUrl/api/dashboards/uid/$($item.uid)" -Headers $headers -TimeoutSec 30
  $dashboard = $dashResponse.dashboard
  $templateValues = Get-TemplateValues -Dashboard $dashboard

  foreach ($panel in Get-Panels -Panels $dashboard.panels) {
    foreach ($target in @($panel.targets)) {
      if ($target.hide -eq $true) { continue }
      $expr = $target.expr
      if (-not $expr) { continue }

      $resolvedExpr = Resolve-QueryVariables -Query $expr -Values $templateValues -RangeMinutes $RangeMinutes -StepSeconds $StepSeconds
      $result = Invoke-PrometheusRangeQuery -PrometheusUrl $PrometheusUrl -Query $resolvedExpr -Start $start -End $end -StepSeconds $StepSeconds

      $row = [pscustomobject]@{
        timestamp = (Get-Date).ToUniversalTime().ToString("o")
        dashboard_uid = $dashboard.uid
        dashboard_title = $dashboard.title
        folder = $item.folderTitle
        panel_id = $panel.id
        panel_title = $panel.title
        panel_type = $panel.type
        ref_id = $target.refId
        datasource_uid = $target.datasource.uid
        duration_ms = $result.DurationMs
        status = $result.Status
        series = $result.Series
        query = $expr
        resolved_query = $resolvedExpr
        error = $result.Error
      }
      $rows.Add($row)

      Write-LogfmtLine -Path $OutLog -Fields @{
        kind = "panel_profile"
        dashboard_uid = $row.dashboard_uid
        dashboard_title = $row.dashboard_title
        folder = $row.folder
        panel_id = $row.panel_id
        panel_title = $row.panel_title
        panel_type = $row.panel_type
        ref_id = $row.ref_id
        datasource_uid = $row.datasource_uid
        duration_ms = $row.duration_ms
        status = $row.status
        series = $row.series
        query = $row.query
        error = $row.error
      }
    }
  }
}

$rows |
  Sort-Object duration_ms -Descending |
  Export-Csv -LiteralPath $OutCsv -NoTypeInformation -Encoding UTF8

Publish-PanelMetrics -Rows $rows.ToArray() -PushgatewayUrl $PushgatewayUrl -Job $PushgatewayJob

$rows |
  Sort-Object duration_ms -Descending |
  Select-Object -First $Top dashboard_title, panel_title, panel_id, ref_id, duration_ms, status, series, query |
  Format-Table -AutoSize
