# observability-drill

A small .NET service wired for OpenTelemetry. It has traces, metrics, and structured logs that carry the trace id.
Prometheus raises alerts on symptoms, Grafana shows a dashboard, Jaeger holds the traces, and each alert has a
runbook. A drill injects three failures, one at a time. It checks that each one fires exactly the alert I expected,
and shows where its cause appears in the telemetry. The service is only a vehicle: the monitoring around it is
the content. This is a local portfolio lab, not on-call experience.

## What this proves

- **Every failure was detected by the alert I predicted, and only that alert.** In
  [evidence/drill-output.txt](evidence/drill-output.txt), the baseline fired no alert. The downstream 500 fired the
  error-ratio alert after 56 s. The 3-second downstream fired the latency alert after 58 s. The database
  connection pool exhaustion fired the error-ratio alert after 58 s. In every case the other alert did not even
  go pending.
- **The cause is in the telemetry, not in the alert.** Failures 1 and 3 fire the same alert. The trace and the
  log tell them apart. In failure 1 the outgoing `GET` to the stub fails with status 500. In failure 3 the
  `db connection open (pool)` span fails after 999 ms with SqlClient's "obtaining a connection from the pool"
  timeout, and the connections-in-use gauge peaked at 5 of 5. [RUNBOOK.md](RUNBOOK.md) is written around that.
- **A log line leads to its trace.** Trace id `5dde4499461f689ffcce844b05df46c2` is copied from an error log line
  and found in Jaeger with all 5 spans, the stub's span included:
  [evidence/trace-log-pair.txt](evidence/trace-log-pair.txt).

## How this was built

- **Expected alerts first.** The table below was committed (`50a1d98`) before the drill had ever run. Each
  failure is designed to hit exactly one symptom:
  - The HttpClient timeout is 10 s, well above the 3 s slowdown, so failure 2 slows requests down without
    failing them.
  - The pool settings are `Max Pool Size=5;Connect Timeout=1`. In failure 3, waiting requests fail after about 1 s,
    well under the 2 s latency threshold.
- **The vehicle** (`src/Vehicle/Program.cs`): `/work` opens a pooled connection inside its own span, runs one
  query, releases the connection, then calls the downstream. Every failure goes through one helper. It sets the
  span status and a `vehicle.failure.cause` tag, increments `vehicle.work.failures{cause}`, and logs an error with
  `FailureCause`. The JSON console logs include the `TraceId` and `SpanId` scopes.
- **The stub** (`src/DownstreamStub`): `GET /data`, switched between `normal`, `error` (500) and `slow` (3 s) by
  `POST /mode/{mode}`.
- **Load:** `tools/LoadGen` runs as a container, which `scripts/load.ps1` starts and stops. It sends paced
  requests at 20 per second.
- **Failure 3 needed a real cause, not a fake one.** Another SQL session takes a table lock (`TABLOCKX`) and
  holds it. The service's queries block inside the database while holding all 5 pooled connections, so every
  new request waits for the pool and gives up after 1 s. I checked this by hand before writing it into the drill.
- **Two things found while building it:**
  - The Vehicle image needs `aspnet:10.0-noble-chiseled-extra`, not the plain chiseled one. SqlClient needs ICU,
    and the plain image runs in globalization-invariant mode, so the service crashed at startup.
  - On Jaeger 2.23 the old trace search (`/api/traces?service=...`) and services list (`/api/services`) answered
    404, so `drill.ps1` uses the v3 API (`/api/v3/traces`) throughout. v3 returns OTLP JSON. It also answers 404
    "No traces found" for an empty search, and for a trace whose spans have not been exported yet. The drill
    treats the first as empty and retries the second for a few seconds.

## Key decision

**Alert on symptoms, not causes.** There are two alerts, both on `/work` as a caller experiences it:

- `VehicleHighErrorRatio`: more than 5% of requests answered 5xx.
- `VehicleHighLatencyP95`: p95 above 2 s.

Each uses a **2-minute window** and must hold for 30 s (`for: 30s`). The plan said 5 minutes. I shortened it so
the drill finishes in 15–17 minutes, so these are not 5-minute rules. Causes are found afterwards, from traces,
logs and the runbook. Reasoning: [docs/adr-001-symptom-alerts.md](docs/adr-001-symptom-alerts.md).

**Metrics exporter: OTLP into Prometheus' OTLP receiver.** The OpenTelemetry Prometheus exporter package
(`OpenTelemetry.Exporter.Prometheus.AspNetCore`) is still only a beta, `1.21.0-beta.1`, while everything else is
the stable 1.21.0. So the service pushes metrics over OTLP every 5 s to Prometheus, which runs with
`--web.enable-otlp-receiver`. There is no Collector to run. `service.name` becomes the `job` label. One
consequence: Prometheus does not scrape the service, so there is no `up` series for it. Check
`http_server_request_duration_seconds_count{job="vehicle"}` instead.

## Expected alerts (written before the first drill run)

| Failure | How it is injected | Expected alert | Why only that one |
|---|---|---|---|
| 1. Downstream returns 500 | stub mode `error` | `VehicleHighErrorRatio` only | the 500 comes back in milliseconds, so latency stays low |
| 2. Downstream slows to 3 s | stub mode `slow` | `VehicleHighLatencyP95` only | the HttpClient timeout is 10 s, well above 3 s, so requests are slow but succeed |
| 3. Database connection exhaustion | another session holds a lock on the table; the service's queries block and hold all 5 pooled connections | `VehicleHighErrorRatio` only | with `Max Pool Size=5` and `Connect Timeout=1`, waiting requests fail after about 1 s, below the 2 s p95 threshold |

## Run it

You need Docker Desktop (Linux containers). The images build inside Docker, so you don't need the .NET SDK.

```powershell
docker compose up -d --build --wait
```

The first run pulls SQL Server 2022, Prometheus, Grafana and Jaeger. The service creates its database and a
100-row table on startup. Then:

- <http://127.0.0.1:5012/work>: the service (200).
- Grafana at <http://localhost:3000/d/vehicle-drill>, login admin / admin (lab only). The dashboard is
  provisioned on startup.
- Jaeger at <http://localhost:16686>, Prometheus at <http://localhost:9090/alerts>.

Run the drill:

```powershell
.\drill.ps1
```

It takes 15–17 minutes. It starts the load, runs a 150 s baseline, then runs the three failures. For each
failure it waits up to 5 minutes for the alert, keeps the failure in place for 60 s after the alert fires,
prints the cause from Jaeger and the logs, then recovers and waits until no alert is left. It writes
`evidence/drill-output.txt`, `evidence/baseline.txt` and `evidence/trace-log-pair.txt`, and exits 1 if anything
differed from the table. If it stops on an error, it resets the stub and stops the load (checked by running it with the stack down).
It does not release a failure-3 table lock; that lock ends by itself within 6 minutes (see Troubleshooting).

For traffic without the drill, run `.\scripts\load.ps1` (start) and `.\scripts\load.ps1 -Stop`.

Remove everything, the database volume included:

```powershell
docker compose --profile load down -v
```

The scripts were tested in Windows PowerShell 5.1. They are written to run in PowerShell 7 too, but that is
untested.

## Results

From [evidence/drill-output.txt](evidence/drill-output.txt) (2026-12-07, 20 requests/s):

| | Alert that fired | Time to detect | Other alerts | Symptoms during the failure | Cause, as the telemetry shows it |
|---|---|---|---|---|---|
| Baseline, 150 s | none | n/a | none | errors 0.0%, p95 0.02 s | n/a |
| 1. Downstream 500 | `VehicleHighErrorRatio` | 56 s | none | errors 98.7%, p95 0.02 s | span `GET http://stub:8080/data` status 500; logs `FailureCause=downstream_error` |
| 2. Downstream 3 s | `VehicleHighLatencyP95` | 58 s | none | errors 0.0%, p95 4.87 s (estimated) | 2,999 of 3,000 ms in the outgoing `GET`; database span 0.7 ms; no error logs |
| 3. Pool exhaustion | `VehicleHighErrorRatio` | 58 s | none | errors 99.6%, p95 1.45 s (estimated) | span `db connection open (pool)` fails after 999 ms (pool timeout); logs `FailureCause=db_pool_timeout`; connections in use peaked at 5 of 5 |

"Time to detect" runs from injecting the failure until the alert is **firing**. Most of the 56–58 s is by design:

- 30 s of `for`;
- up to 10 s between evaluations;
- up to 5 s before the next metrics push;
- a few seconds before the ratio over the 2-minute window crosses the threshold.

After each recovery it took 130 s for every alert to clear: the bad minute has to leave the 2-minute window.

A second run from a fresh clone, on a newly built stack, gave the same result: no alert at the baseline, and
each failure fired exactly its expected alert, after 60 s, 58 s and 60 s
([evidence/drill-output-rerun.txt](evidence/drill-output-rerun.txt), 15.1 minutes in all).

**About the p95 numbers.** Prometheus estimates p95 from histogram buckets. It assumes requests are spread
evenly inside a bucket. In failure 2 every request took 3.0 s (the trace shows 3,000 ms), but they all fall in
the 3–5 s bucket, so the estimate reads 4.87 s. In failure 3 the 1 s pool timeouts fall in the 1–1.5 s bucket,
and the estimate reads 1.45 s. Both estimates fall on the correct side of the 2 s threshold, and they are
estimates, not measurements.

In failure 3, 15 requests also failed as `db_error`. They already held a connection when the lock was taken,
and their query blocked until the 30 s command timeout (the logs mark them `FailureCause=db_error`). There were
15 of them over the whole failure, against about 2,300 pool timeouts: far too few to move the p95.

## Following one trace id

During failure 1, `drill.ps1` took an error log line from `docker compose logs vehicle`:

```
"Message":"downstream_error: Downstream returned 500", ... "TraceId":"5dde4499461f689ffcce844b05df46c2"
```

It fetched the same id from Jaeger (`/api/v3/traces/5dde4499461f689ffcce844b05df46c2`):

```
vehicle          GET /work                      1.2 ms  http.status=502  error=True
vehicle          db connection open (pool)      0.0 ms
vehicle          SELECT dbo.Items               0.7 ms
vehicle          GET                            0.4 ms  http.status=500  error=True
downstream-stub  GET /data                      0.1 ms  http.status=500  error=True
```

The log line's `SpanId` (`6a27bf3ab70dab41`) is the `GET /work` server span. Both texts are copied in full in
[evidence/trace-log-pair.txt](evidence/trace-log-pair.txt).

## Trade-offs

- **Symptom alerts against cause alerts.** An alert means callers are affected, and causes I didn't foresee are
  still caught. A full pool that nobody notices wakes no one. The price is that the alert says nothing about
  where to look. Failures 1 and 3 fire the same alert, and the runbook, traces and logs have to do that work.
  A slow build-up (a connection leak, a disk filling) is also only caught once callers feel it.
- **100% sampling here, tail sampling in production.** Every request is traced (`AlwaysOnSampler`), which is fine
  at 20 requests/s, and every error log line then has a trace to open. At real traffic I would keep every
  error trace and every slow trace and sample the rest. That needs tail sampling in an OpenTelemetry
  Collector, because the decision can only be made once the trace is complete. Head sampling would throw most
  failing traces away.
- **A 2-minute window against 5 minutes.** A shorter window detects sooner and makes the drill practical, but it
  fires on shorter blips. In production I would start at 5 minutes.

## What is deliberately not here

- Alertmanager, notifications, SLOs and error budgets. Alerts are read from Prometheus' own API.
- An OpenTelemetry Collector. It is not needed for this setup; it would be the place for tail sampling.
- Logs in a log store (Loki or similar). The logs are read with `docker compose logs`; the point is the trace
  id in each line.
- A measured time to diagnose. The drill finds the cause by script, which says nothing about how fast a person
  would.

## Done checklist

- [x] `docker compose up -d` then `./drill.ps1` runs baseline and 3 failures, printing time to detect and the
  cause-identifying signal ([evidence/drill-output.txt](evidence/drill-output.txt))
- [x] Each failure fires exactly one expected alert; the baseline fires none
  ([evidence/baseline.txt](evidence/baseline.txt))
- [x] Trace or log evidence for each root cause captured (the "cause, from the telemetry" lines per failure in
  the drill output)
- [x] Runbook for each alert ([RUNBOOK.md](RUNBOOK.md))
- [x] One trace id followed across a log line and its trace
  ([evidence/trace-log-pair.txt](evidence/trace-log-pair.txt))
- [x] I can explain every file without looking at it

## Versions used

Windows 11, Docker Desktop (Docker 29.9.2), .NET 10 (`net10.0`, built with SDK 11.0.100), OpenTelemetry .NET
1.21.0, Microsoft.Data.SqlClient 8.0.0, SQL Server 2022 (`mssql/server:2022-latest`, Developer edition),
Prometheus v3.16.0, Grafana 13.3.2, Jaeger 2.23.0. Runtime images: `aspnet:10.0-noble-chiseled-extra`
(Vehicle), `aspnet:10.0-noble-chiseled` (stub), `runtime:10.0-noble-chiseled` (load generator). Tested on
x86-64 Windows with Docker Desktop only. SQL Server has no ARM64 Linux image, so on an ARM Mac it needs x86
emulation; that is untested.

## Troubleshooting

- **The `vehicle` container exits at startup with a globalization error:** the image was built on the plain
  chiseled runtime. It needs `-extra` (ICU).
- **`docker compose up --wait` times out on `sql`:** SQL Server needs about 2 GB of memory; give Docker Desktop
  more, or stop other stacks.
- **Port 3000, 5012, 5013, 9090, 14330 or 16686 in use:** change the host side of the port in
  `docker-compose.yml`. SQL is on 14330, so a local SQL Server on 1433 is not affected.
- **Jaeger API calls answer 404:** on 2.23 the old search endpoints answered 404; use `/api/v3/traces` and
  `/api/v3/services`. A v3 404 "No traces found" just means the search matched nothing (yet).
- **The drill reports an alert at the baseline:** an earlier failure is still inside the 2-minute window. The
  drill waits for alerts to clear before the baseline; if you injected something by hand, wait 2–3 minutes.
- **Failure 3 stays in place:** the lock runs for at most 6 minutes. To end it early, run the kill statement
  from `drill.ps1` (it kills the session waiting on `WAITFOR`).

## License

MIT, see [LICENSE](LICENSE).
