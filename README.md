# observability-drill

(Work in progress: this commit fixes the expected-alert table before any drill has run.)

## Expected alerts (written before the first drill run)

Two symptom alerts on `/work`, over a **2-minute** window (shortened from 5 minutes so the drill is practical),
each needing to hold for 30 s:

- `VehicleHighErrorRatio`: more than 5% of requests answered 5xx.
- `VehicleHighLatencyP95`: p95 request duration above 2 s.

| Failure | How it is injected | Expected alert | Why only that one |
|---|---|---|---|
| 1. Downstream returns 500 | stub mode `error` | `VehicleHighErrorRatio` only | the 500 comes back in milliseconds, so latency stays low |
| 2. Downstream slows to 3 s | stub mode `slow` | `VehicleHighLatencyP95` only | the HttpClient timeout is 10 s, well above 3 s, so requests are slow but succeed |
| 3. Database connection exhaustion | another session holds a lock on the table; the service's queries block and hold all 5 pooled connections | `VehicleHighErrorRatio` only | with `Max Pool Size=5` and `Connect Timeout=1`, waiting requests fail after about 1 s, below the 2 s p95 threshold |

Failures 1 and 3 share the error-ratio alert on purpose. They are told apart by the trace and the log (the
runbook's job), not by a third alert.
