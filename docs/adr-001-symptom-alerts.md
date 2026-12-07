# ADR-001: Alert on symptoms, not causes

Status: accepted. Date: 2026-12-07.

## Context

The vehicle service has two dependencies: a SQL Server database and a downstream HTTP service. The drill
breaks it in three ways: the downstream returns 500, the downstream becomes slow, and the database
connection pool runs out. I could write one alert per cause, for example "downstream 5xx", "pool
connections in use = 5" and "SQL wait time high". Or I could write alerts only on what a caller of `/work`
actually sees: failed requests and slow requests.

## Decision

There are two alerts, both on symptoms of `/work`: an error ratio above 5% and a p95 latency above 2 s,
each over a 2-minute window and each holding for 30 s. Causes are found after the alert fires, from the
traces, the logs (each error log line carries a `FailureCause` and a `TraceId`) and the `vehicle_work_failures_total{cause}`
counter. RUNBOOK.md has the steps. The cause counter and the connections-in-use gauge are on the dashboard
for diagnosis, and nothing alerts on them.

## Consequences

- **Good:** an alert means users are affected. A full pool that callers do not notice does not page anyone.
  A new cause that I did not think of (a bad deploy, a certificate expiry) still fires one of the two alerts.
- **Good:** a few alerts are cheap to keep correct. The drill checks each one against a real failure.
- **Cost:** the alert does not say what is wrong. Failures 1 and 3 fire the same alert, and the on-call
  person has to open a trace or a log to tell them apart. The runbook has to be good, and the error logs
  have to carry the trace id.
- **Cost:** a symptom alert fires late for a cause that builds up slowly, for example a connection leak
  that fills the pool over an hour. A cause-based warning that does not page (a ticket, for example) could
  cover that case later. I have not added one here.
- **Window:** 2 minutes is shorter than the 5 minutes I would start from in production. I shortened it so
  the drill finishes in about 20 minutes. A shorter window fires sooner, and it also fires on shorter
  blips.

## Also decided: 100% trace sampling

Every request is traced (`AlwaysOnSampler`). At 20 requests per second on one machine, the cost does not
matter, and every error log line has a trace to open. At real traffic I would keep all error and slow
traces and sample the rest. That needs tail sampling in an OpenTelemetry Collector, because the decision
can only be made once the request has finished. Head sampling in the service would drop most of the
failing traces before anyone knew they were failing.
