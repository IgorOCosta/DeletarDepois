param(
  [string]$GrafanaUrl = "http://grafana:3000",
  [string]$PrometheusUrl = "http://prometheus:9090",
  [string]$PushgatewayUrl = "http://pushgateway:9091",
  [string]$Username = "admin",
  [string]$Password = "admin",
  [int]$RangeMinutes = 5,
  [int]$StepSeconds = 60,
  [int]$Top = 20,
  [int]$IntervalSeconds = 600,
  [string]$OutLog = "/var/log/grafana/panel-profiler.log",
  [string]$OutCsv = "/var/log/grafana/panel-profiler.csv"
)

$ErrorActionPreference = "Continue"

while ($true) {
  $startedAt = Get-Date
  Write-Host "Starting Grafana panel profiling at $($startedAt.ToString("o"))"

  try {
    & /app/profile-grafana-panels.ps1 `
      -GrafanaUrl $GrafanaUrl `
      -PrometheusUrl $PrometheusUrl `
      -Username $Username `
      -Password $Password `
      -RangeMinutes $RangeMinutes `
      -StepSeconds $StepSeconds `
      -Top $Top `
      -OutLog $OutLog `
      -OutCsv $OutCsv `
      -PushgatewayUrl $PushgatewayUrl

    if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) {
      Write-Warning "Panel profiling exited with code $LASTEXITCODE"
    }
  } catch {
    Write-Warning "Panel profiling failed: $($_.Exception.Message)"
  }

  Write-Host "Sleeping for $IntervalSeconds seconds"
  Start-Sleep -Seconds $IntervalSeconds
}
