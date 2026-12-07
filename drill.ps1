<#
.SYNOPSIS
  The drill: a healthy baseline, then three injected failures, one at a time. For each failure it prints which
  alert fired and how long it took (time to detect), checks that no other alert went pending or firing, finds
  the cause in the traces (Jaeger API) and logs, then recovers and waits until no alert is left.
  Writes evidence/drill-output.txt, evidence/baseline.txt and evidence/trace-log-pair.txt. Exits 1 if any
  failure did not fire exactly its expected alert, or the baseline fired one.

  Needs the stack: docker compose up -d. Takes about 15-20 minutes (2-minute alert window, recovery waits).
  Tested in Windows PowerShell 5.1; written to run in PowerShell 7 too (untested).
#>
param([int]$HoldAfterFiringSeconds = 60)
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
$prometheus = "http://127.0.0.1:9090"; $jaeger = "http://127.0.0.1:16686"; $stub = "http://127.0.0.1:5013"
$total = [Diagnostics.Stopwatch]::StartNew()
$out = New-Object System.Collections.Generic.List[string]
function Write-Out([string]$text) { Write-Host $text; $out.Add($text) }
function Get-Stamp { Get-Date -Format "HH:mm:ss" }

function Invoke-Docker([string[]]$arguments) {
    $ErrorActionPreference = "Continue"   # docker compose writes progress to stderr
    $output = & docker @arguments 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { $output | Write-Host; throw "docker $($arguments -join ' ') failed" }
    $output
}
function Invoke-PromQL([string]$query) {
    (Invoke-RestMethod "$prometheus/api/v1/query?query=$([uri]::EscapeDataString($query))").data.result
}
function Get-ActiveAlerts {
    # Every alert that is pending (condition true, waiting out `for`) or firing.
    @((Invoke-RestMethod "$prometheus/api/v1/alerts").data.alerts | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Name = $_.labels.alertname; State = $_.state } })
}
function Get-Symptoms {
    $ratio = Invoke-PromQL '(sum(rate(http_server_request_duration_seconds_count{job="vehicle",http_route="/work",http_response_status_code=~"5.."}[2m])) or vector(0)) / sum(rate(http_server_request_duration_seconds_count{job="vehicle",http_route="/work"}[2m]))'
    $p95 = Invoke-PromQL 'histogram_quantile(0.95, sum by (le) (rate(http_server_request_duration_seconds_bucket{job="vehicle",http_route="/work"}[2m])))'
    $rate = Invoke-PromQL 'sum(rate(http_server_request_duration_seconds_count{job="vehicle",http_route="/work"}[1m]))'
    function Value($r) { if ($r) { [double]$r[0].value[1] } else { [double]::NaN } }
    "error ratio {0:P1}, p95 {1:N2} s, rate {2:N1} req/s" -f (Value $ratio), (Value $p95), (Value $rate)
}
function Set-StubMode([string]$mode) { Invoke-RestMethod -Method Post "$stub/mode/$mode" | Out-Null }
# Jaeger 2.x query API v3 (the old /api/traces endpoints answer 404). It returns OTLP JSON; flatten it to one
# object per span.
function Get-OtlpValue($value) {
    foreach ($kind in "stringValue", "intValue", "doubleValue", "boolValue") { if ($null -ne $value.$kind) { return $value.$kind } }
}
function ConvertFrom-Otlp($result) {
    foreach ($rs in @($result.resourceSpans | Where-Object { $_ })) {
        $service = Get-OtlpValue (($rs.resource.attributes | Where-Object { $_.key -eq "service.name" }).value)
        foreach ($s in @($rs.scopeSpans | ForEach-Object { $_.spans } | Where-Object { $_ })) {
            $attributes = @{}; foreach ($a in @($s.attributes | Where-Object { $_ })) { $attributes[$a.key] = Get-OtlpValue $a.value }
            $exception = $s.events | Where-Object { $_.name -eq "exception" } | Select-Object -First 1
            [pscustomobject]@{
                TraceId = $s.traceId; SpanId = $s.spanId; Service = $service; Name = $s.name
                Start = [decimal]$s.startTimeUnixNano
                DurationMs = ([decimal]$s.endTimeUnixNano - [decimal]$s.startTimeUnixNano) / 1e6
                Attributes = $attributes
                Error = ($s.status.code -eq 2 -or $s.status.code -eq "STATUS_CODE_ERROR")
                StatusMessage = $s.status.message
                ExceptionMessage = if ($exception) { Get-OtlpValue (($exception.attributes | Where-Object { $_.key -eq "exception.message" }).value) }
            }
        }
    }
}
# Spans of up to 20 vehicle traces from the last 3 minutes that match $query (query.attributes, query.duration_min).
function Find-JaegerSpans([hashtable]$query) {
    $now = (Get-Date).ToUniversalTime()
    $parts = @("query.service_name=vehicle", "query.search_depth=20",
        "query.start_time_min=$($now.AddMinutes(-3).ToString('yyyy-MM-ddTHH:mm:ssZ'))",
        "query.start_time_max=$($now.AddMinutes(1).ToString('yyyy-MM-ddTHH:mm:ssZ'))") +
        ($query.GetEnumerator() | ForEach-Object { "$($_.Key)=$([uri]::EscapeDataString($_.Value))" })
    try { $response = Invoke-RestMethod "$jaeger/api/v3/traces?$($parts -join '&')" }
    catch { if ("$($_.ErrorDetails.Message)" -like "*No traces found*") { return @() } throw }   # v3 answers 404 for an empty search
    @(ConvertFrom-Otlp $response.result)
}
# Spans are exported in batches every few seconds, so a very recent trace may not be in Jaeger yet: retry for up to 20 s.
function Get-JaegerTrace([string]$traceId) {
    for ($try = 1; ; $try++) {
        try { return @(ConvertFrom-Otlp (Invoke-RestMethod "$jaeger/api/v3/traces/$traceId").result) }
        catch { if ($try -ge 10 -or "$($_.ErrorDetails.Message)" -notlike "*No traces found*") { throw "Trace $traceId not found in Jaeger: $_" } }
        Start-Sleep -Seconds 2
    }
}
function Get-TraceCount($spans) { @($spans | Select-Object -ExpandProperty TraceId -Unique).Count }
function Get-ErrorLogs([string]$cause) {
    $lines = Invoke-Docker @("compose", "logs", "vehicle", "--since", "3m", "--no-log-prefix")
    @($lines | Where-Object { $_ -like "{*" } | ForEach-Object { try { $_ | ConvertFrom-Json } catch { } } |
        Where-Object { $_.LogLevel -eq "Error" -and $_.State.FailureCause -eq $cause })
}
function Get-TraceIdFromLog($entry) { ($entry.Scopes | Where-Object { $_.TraceId } | Select-Object -First 1).TraceId }

# Wait until no alert is pending or firing (after a recovery), up to $limit seconds.
function Wait-AlertsClear([int]$limit = 420) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt $limit) {
        if ((Get-ActiveAlerts).Count -eq 0) { return $watch.Elapsed.TotalSeconds }
        Start-Sleep -Seconds 5
    }
    throw "Alerts did not clear within $limit s"
}

# If anything throws, put the stub back to normal and stop the load before exiting, so the stack is left healthy.
trap {
    Write-Host "Drill stopped by an error; resetting the stub and stopping the load."
    try { Set-StubMode "normal" } catch { }
    try { Invoke-Docker @("compose", "--profile", "load", "stop", "loadgen") | Out-Null } catch { }
    break
}

# ------------------------------------------------------------------ start
Write-Host "Starting load (20 req/s) and checking the stack..."
Set-StubMode "normal"
Invoke-Docker @("compose", "--profile", "load", "up", "-d", "--build", "loadgen") | Out-Null
Write-Host "Waiting until no alert is pending or firing (left over from an earlier run)..."
Wait-AlertsClear | Out-Null
Write-Out "Drill, $(Get-Date -Format 'yyyy-MM-dd HH:mm') local. Load: 20 requests/s to /work (loadgen container)."
Write-Out "Alerts: VehicleHighErrorRatio (5xx > 5%) and VehicleHighLatencyP95 (p95 > 2 s), 2-minute window, for: 30s,"
Write-Out "evaluated every 10 s; metrics pushed every 5 s. Time to detect = from injecting the failure to the alert FIRING."
$failuresSeen = 0

# ------------------------------------------------------------------ baseline
Write-Out ""
Write-Out "BASELINE: healthy traffic for 150 s (the 2-minute window plus the 30 s 'for'), alerts checked every 10 s"
$base = New-Object System.Collections.Generic.List[string]
$base.Add("Baseline, $(Get-Date -Format 'yyyy-MM-dd HH:mm') local: healthy traffic (20 req/s), stub mode normal, no failure injected.")
$base.Add("Every 10 s: the alerts Prometheus reports as pending or firing (the ALERTS series), and the two symptoms.")
$baselineAlerts = 0
for ($i = 0; $i -le 15; $i++) {
    $active = Get-ActiveAlerts
    $baselineAlerts += $active.Count
    $names = if ($active.Count) { ($active | ForEach-Object { "$($_.Name) ($($_.State))" }) -join ", " } else { "none" }
    $base.Add(("{0}  alerts: {1,-6}  {2}" -f (Get-Stamp), $names, (Get-Symptoms)))
    if ($i -lt 15) { Start-Sleep -Seconds 10 }
}
$alertsSeries = Invoke-PromQL 'ALERTS'
$base.Add("Query ALERTS at the end: $(if ($alertsSeries) { $alertsSeries.Count } else { 0 }) series (empty means no alert pending or firing).")
$base.Add($(if ($baselineAlerts -eq 0) { "RESULT: no alert during the baseline." } else { "RESULT: $baselineAlerts alert observations during the baseline." }))
$base | Set-Content evidence\baseline.txt -Encoding UTF8
Write-Out "  $($base[-2])"
Write-Out "  $(Get-Symptoms)"
Write-Out "  $($base[-1])"
if ($baselineAlerts -gt 0) { $failuresSeen++ }

# ------------------------------------------------------------------ one failure
function Invoke-Failure([string]$title, [string]$expected, [scriptblock]$inject, [scriptblock]$recover, [scriptblock]$findCause) {
    Write-Out ""
    Write-Out $title
    Write-Out "  expected: $expected only"
    Write-Out "  before:   $(Get-Symptoms)"
    $seen = @{}
    & $inject
    $injectedAt = Get-Stamp
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $detect = $null
    while ($watch.Elapsed.TotalSeconds -lt 300) {
        foreach ($a in Get-ActiveAlerts) {
            if (-not $seen.ContainsKey($a.Name) -or $a.State -eq "firing") { $seen[$a.Name] = $a.State }
            if ($a.Name -eq $expected -and $a.State -eq "firing" -and -not $detect) { $detect = $watch.Elapsed.TotalSeconds }
        }
        if ($detect -and $watch.Elapsed.TotalSeconds -ge $detect + $HoldAfterFiringSeconds) { break }
        Start-Sleep -Seconds 2
    }
    Write-Out "  injected: $injectedAt"
    if ($detect) { Write-Out ("  DETECTED: {0} firing after {1:N0} s" -f $expected, $detect) }
    else { Write-Out "  NOT DETECTED within 300 s" }
    Write-Out "  during:   $(Get-Symptoms)"
    $others = @($seen.Keys | Where-Object { $_ -ne $expected })
    $exactlyOne = $detect -and $others.Count -eq 0
    Write-Out ("  alerts seen while the failure lasted ({0:N0} s): {1}" -f $watch.Elapsed.TotalSeconds, (($seen.GetEnumerator() | ForEach-Object { "$($_.Key) ($($_.Value))" }) -join ", "))
    Write-Out "  exactly the expected alert: $(if ($exactlyOne) { 'YES' } else { 'NO' })"
    Write-Out "  cause, from the telemetry:"
    foreach ($line in (& $findCause)) { Write-Out "    $line" }
    & $recover
    $cleared = Wait-AlertsClear
    Write-Out ("  recovered: failure removed; no alert pending or firing {0:N0} s later" -f $cleared)
    if (-not $exactlyOne) { $script:failuresSeen++ }
}

# ------------------------------------------------------------------ failure 1
Invoke-Failure "FAILURE 1: downstream returns 500" "VehicleHighErrorRatio" { Set-StubMode "error" } { Set-StubMode "normal" } {
    $spans = Find-JaegerSpans @{ "query.attributes" = '{"error":"true"}' }
    $span = $spans | Where-Object { $_.Name -eq "GET" -and $_.Attributes["http.response.status_code"] -eq 500 } | Select-Object -First 1
    $server = $spans | Where-Object { $_.Name -eq "GET /work" -and $_.TraceId -eq $span.TraceId } | Select-Object -First 1
    "trace: $(Get-TraceCount ($spans | Where-Object { $_.Error })) error traces found (search limit 20); the failing span is the outgoing call '$($span.Name)' to $($span.Attributes['url.full']), http.response.status_code=$($span.Attributes['http.response.status_code']); the server span answered $($server.Attributes['http.response.status_code']) with vehicle.failure.cause=$($server.Attributes['vehicle.failure.cause'])"
    $logs = Get-ErrorLogs "downstream_error"
    $entry = $logs[[int]($logs.Count / 2)]   # from the middle of the failure, so its trace has surely been exported
    $traceId = Get-TraceIdFromLog $entry
    "log: $($logs.Count) error lines with FailureCause=downstream_error, e.g. '$($entry.Message)' with TraceId $traceId"
    # Follow that trace id from the log line into Jaeger, and keep both as text.
    $trace = Get-JaegerTrace $traceId
    $pair = New-Object System.Collections.Generic.List[string]
    $pair.Add("One trace id followed from a log line to its trace. Recorded during drill failure 1 (downstream returns 500), $(Get-Date -Format 'yyyy-MM-dd HH:mm') local.")
    $pair.Add(""); $pair.Add("Log line (docker compose logs vehicle), copied as written:"); $pair.Add(($entry | ConvertTo-Json -Depth 6 -Compress))
    $pair.Add(""); $pair.Add("Trace $traceId from the Jaeger API ($jaeger/api/v3/traces/$traceId), spans in start order:")
    foreach ($s in ($trace | Sort-Object Start)) {
        $pair.Add(("  {0,-16} {1,-26} {2,7:N1} ms  http.status={3,-4} error={4,-5} spanId={5}" -f $s.Service, $s.Name, $s.DurationMs, $s.Attributes["http.response.status_code"], $s.Error, $s.SpanId))
    }
    $pair.Add(""); $pair.Add("Open it in the UI: http://localhost:16686/trace/$traceId")
    $pair | Set-Content evidence\trace-log-pair.txt -Encoding UTF8
    "trace-log pair: log TraceId $traceId found in Jaeger with $($trace.Count) spans (evidence/trace-log-pair.txt)"
}

# ------------------------------------------------------------------ failure 2
Invoke-Failure "FAILURE 2: downstream slows to 3 s" "VehicleHighLatencyP95" { Set-StubMode "slow" } { Set-StubMode "normal" } {
    $spans = Find-JaegerSpans @{ "query.duration_min" = "2s" }
    $traceId = ($spans | Where-Object { $_.Name -eq "GET /work" -and $_.DurationMs -gt 2000 } | Select-Object -First 1).TraceId
    $trace = Get-JaegerTrace $traceId
    $server = $trace | Where-Object { $_.Name -eq "GET /work" } | Select-Object -First 1
    "trace: $(Get-TraceCount $spans) traces over 2 s found (search limit 20); in trace $traceId the request took {0:N0} ms" -f $server.DurationMs
    foreach ($s in ($trace | Where-Object { $_.Name -ne "GET /work" } | Sort-Object DurationMs -Descending | Select-Object -First 2)) { "  of which: {0} '{1}' {2:N0} ms" -f $s.Service, $s.Name, $s.DurationMs }
    $db = $trace | Where-Object { $_.Name -like "SELECT*" } | Select-Object -First 1
    "  database span '{0}' {1:N1} ms: the time is in the downstream call, not the database" -f $db.Name, $db.DurationMs
    "log: $((Get-ErrorLogs 'downstream_timeout').Count) error lines (slow requests still succeed, so the logs stay quiet; the trace is the signal)"
}

# ------------------------------------------------------------------ failure 3
$lockSql = "BEGIN TRAN; UPDATE dbo.Items WITH (TABLOCKX) SET Name = Name; WAITFOR DELAY '00:06:00'; ROLLBACK;"
$killSql = "DECLARE @s int; SELECT TOP (1) @s = session_id FROM sys.dm_exec_requests WHERE wait_type = 'WAITFOR'; IF @s IS NOT NULL EXEC('KILL ' + @s); SELECT @s AS killed_session;"
$sqlcmd = @("compose", "exec", "-T", "sql", "/opt/mssql-tools18/bin/sqlcmd", "-C", "-S", "localhost", "-U", "sa", "-P", "Drill_Dev_Pass1", "-d", "Drill", "-Q")
Invoke-Failure "FAILURE 3: database connection pool exhaustion (another session locks the table)" "VehicleHighErrorRatio" {
    Invoke-Docker (@("compose", "exec", "-d", "sql", "/opt/mssql-tools18/bin/sqlcmd", "-C", "-S", "localhost", "-U", "sa", "-P", "Drill_Dev_Pass1", "-d", "Drill", "-Q", $lockSql)) | Out-Null
} {
    Invoke-Docker ($sqlcmd + $killSql) | Out-Null
} {
    $spans = Find-JaegerSpans @{ "query.attributes" = '{"error":"true"}' }
    $open = $spans | Where-Object { $_.Name -eq "db connection open (pool)" -and $_.Error } | Select-Object -First 1
    "trace: $(Get-TraceCount ($spans | Where-Object { $_.Error })) error traces found (search limit 20); failing span 'db connection open (pool)' after {0:N0} ms, exception: {1}" -f $open.DurationMs, $open.ExceptionMessage
    $logs = Get-ErrorLogs "db_pool_timeout"
    $entry = $logs | Select-Object -Last 1
    "log: $($logs.Count) error lines with FailureCause=db_pool_timeout, e.g. '$($entry.Message)' with TraceId $(Get-TraceIdFromLog $entry)"
    $blocked = Get-ErrorLogs "db_error"
    "log: $($blocked.Count) error lines with FailureCause=db_error (queries that held a connection, blocked by the lock, until the 30 s command timeout)"
    $inUse = Invoke-PromQL 'max_over_time(sum(vehicle_db_connections_in_use{job="vehicle"})[3m:5s])'
    "metric: DB connections in use peaked at $(if ($inUse) { $inUse[0].value[1] } else { '?' }) of 5 (saturation panel)"
    "what tells it apart from failure 1: the failing span is the pool wait and the logs say db_pool_timeout, not a downstream status"
}

# ------------------------------------------------------------------ end
Invoke-Docker @("compose", "--profile", "load", "stop", "loadgen") | Out-Null
Write-Out ""
Write-Out ("Drill finished in {0:N1} minutes. {1}" -f $total.Elapsed.TotalMinutes, $(if ($failuresSeen -eq 0) { "Baseline: no alert. Each failure fired exactly its expected alert." } else { "$failuresSeen check(s) did not go as expected (see above)." }))
$out | Set-Content evidence\drill-output.txt -Encoding UTF8
if ($failuresSeen -gt 0) { exit 1 }
