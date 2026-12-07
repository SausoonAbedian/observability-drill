# Runbook: vehicle service

Two alerts, both on what a caller of `/work` sees. Neither one says why it fired: that is what the steps
below are for. Dashboard: Grafana, http://localhost:3000/d/vehicle-drill (admin / admin). Traces:
Jaeger, http://localhost:16686.

## VehicleHighErrorRatio

**What it means:** over the last 2 minutes, more than 5% of `/work` requests got a 5xx answer, and that has
held for 30 s.

**Check first:** dashboard panel "Error ratio" (http://localhost:3000/d/vehicle-drill?viewPanel=2). Query:

```promql
sum(rate(http_server_request_duration_seconds_count{job="vehicle", http_route="/work", http_response_status_code=~"5.."}[2m]))
  /
sum(rate(http_server_request_duration_seconds_count{job="vehicle", http_route="/work"}[2m]))
```

**Find the cause:**

1. Panel "Failures by cause" (`?viewPanel=5`) shows which `cause` is counting up:
   `downstream_error`, `downstream_timeout`, `db_pool_timeout` or `db_error`.
2. Look at the error logs. Each one carries `FailureCause` and a `TraceId`:
   ```powershell
   docker compose logs vehicle --since 5m --no-log-prefix | Select-String '"LogLevel":"Error"' | Select-Object -Last 5
   ```
3. Open one trace: `http://localhost:16686/trace/<TraceId>`, or search for service `vehicle` with tag
   `error=true`. Find the span that has the error:
   - **The outgoing `GET` span to the stub has status 500 (`downstream_error`):** the dependency is failing.
     The database spans are fine.
   - **The `db connection open (pool)` span failed after about 1 s, with "Timeout expired… obtaining a
     connection from the pool" (`db_pool_timeout`):** every pooled connection is busy. Go to step 4.
   - **The `SELECT dbo.Items` span ran about 30 s and then failed (`db_error`):** queries are blocked inside
     the database.
4. Pool exhaustion: panel "Saturation" (`?viewPanel=4`) shows `vehicle_db_connections_in_use` stuck at 5 of
   5. Find out what is blocking:
   ```powershell
   docker compose exec -T sql /opt/mssql-tools18/bin/sqlcmd -C -S localhost -U sa -P Drill_Dev_Pass1 -d Drill -Q "SELECT session_id, blocking_session_id, wait_type, wait_time, command FROM sys.dm_exec_requests WHERE session_id > 50"
   ```
   The head of the chain is the session that other sessions list as `blocking_session_id` and that is not
   blocked itself.

**Fix:**

- **Downstream failing:** this service cannot fix it. Tell whoever owns the dependency. Retries would not help
  against a steady 500.
- **Database blocking:** end or kill the blocking session. In the drill that is the session waiting on
  `WAITFOR`. Requests recover within seconds, and the alert clears once the 2-minute window no longer holds
  the failures.

## VehicleHighLatencyP95

**What it means:** over the last 2 minutes, the slowest 5% of `/work` requests took more than 2 s, and that
has held for 30 s. The requests may still succeed.

**Check first:** dashboard panel "p95 latency" (http://localhost:3000/d/vehicle-drill?viewPanel=3). Query:

```promql
histogram_quantile(0.95,
  sum by (le) (rate(http_server_request_duration_seconds_bucket{job="vehicle", http_route="/work"}[2m])))
```

**Find the cause:**

1. Search Jaeger for service `vehicle` with Min Duration `2s`. Open one of the traces.
2. Compare the child spans of `GET /work`:
   - **The outgoing `GET` span (and the stub's `GET /data` under it) takes almost all the time:** the
     dependency is slow. The logs stay quiet because slow requests still succeed, so the trace is what
     shows it.
   - **`SELECT dbo.Items` takes the time:** the database is slow or blocked. Check the Saturation panel and
     the blocking query under the other alert.
   - **`db connection open (pool)` takes the time:** requests are waiting for a connection. With
     `Connect Timeout=1` this wait fails after about 1 s, so it usually shows up as errors rather than as
     latency.

**Fix:**

- **Dependency slow:** tell its owner. The HttpClient timeout here is 10 s. Lowering it would turn slow
  successes into fast errors, and the other alert would fire instead. That is a decision to make on purpose,
  not during an incident.
