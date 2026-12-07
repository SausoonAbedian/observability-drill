// The vehicle: one route, /work, that does a small database query and then calls a downstream service.
// It exists to be observed. Traces go to Jaeger and metrics to Prometheus, both over OTLP; logs are JSON on
// stdout and carry the trace id of the request that wrote them.
using System.Diagnostics;
using System.Diagnostics.Metrics;
using Microsoft.Data.SqlClient;
using OpenTelemetry.Exporter;
using OpenTelemetry.Metrics;
using OpenTelemetry.Resources;
using OpenTelemetry.Trace;

var builder = WebApplication.CreateBuilder(args);
var config = builder.Configuration;
// Max Pool Size is small and Connect Timeout short on purpose: when the pool is exhausted, waiters fail after
// about 1 s instead of queueing silently (failure 3 of the drill).
var connectionString = config["DB"] ?? throw new InvalidOperationException("DB connection string missing");
var downstream = new Uri(config["DOWNSTREAM_URL"] ?? "http://localhost:5013");

// Logs: one JSON object per line; scopes include TraceId and SpanId of the current request.
builder.Logging.ClearProviders();
builder.Logging.AddJsonConsole(o => { o.IncludeScopes = true; o.UseUtcTimestamp = true; o.TimestampFormat = "yyyy-MM-ddTHH:mm:ss.fffZ "; });
builder.Logging.Configure(o => o.ActivityTrackingOptions = ActivityTrackingOptions.TraceId | ActivityTrackingOptions.SpanId);

var activitySource = new ActivitySource("Vehicle");
var meter = new Meter("Vehicle");
var failures = meter.CreateCounter<long>("vehicle.work.failures", description: "Failed /work requests by cause");
var connectionsInUse = meter.CreateUpDownCounter<long>("vehicle.db.connections.in_use", description: "Pooled database connections held by requests");

builder.Services.AddOpenTelemetry()
    .ConfigureResource(r => r.AddService("vehicle", serviceInstanceId: Environment.MachineName))
    .WithTracing(t => t
        .SetSampler(new AlwaysOnSampler())   // 100% sampling: right for a lab, see README
        .AddSource("Vehicle")
        .AddAspNetCoreInstrumentation(o => o.Filter = ctx => ctx.Request.Path == "/work")
        .AddHttpClientInstrumentation()
        .AddSqlClientInstrumentation()
        .AddOtlpExporter(o => { o.Endpoint = new Uri(config["OTLP_TRACES"] ?? "http://localhost:4318/v1/traces"); o.Protocol = OtlpExportProtocol.HttpProtobuf; }))
    .WithMetrics(m => m
        .AddMeter("Vehicle")
        .AddAspNetCoreInstrumentation()
        // Bucket edges chosen around the alert threshold (2 s) and the failure modes (1 s pool wait, 3 s downstream).
        .AddView("http.server.request.duration", new ExplicitBucketHistogramConfiguration { Boundaries = [0.025, 0.05, 0.1, 0.25, 0.5, 1, 1.5, 2, 3, 5, 10] })
        .AddOtlpExporter((o, reader) =>
        {
            o.Endpoint = new Uri(config["OTLP_METRICS"] ?? "http://localhost:9090/api/v1/otlp/v1/metrics");
            o.Protocol = OtlpExportProtocol.HttpProtobuf;
            reader.PeriodicExportingMetricReaderOptions.ExportIntervalMilliseconds = 5_000;
        }));

// Timeout well above the slow-downstream failure (3 s), so a slow downstream shows as latency, not errors.
builder.Services.AddHttpClient("downstream", c => { c.BaseAddress = downstream; c.Timeout = TimeSpan.FromSeconds(10); });
var app = builder.Build();
var log = app.Logger;

await EnsureDatabase(connectionString, log);

app.MapGet("/health", () => Results.Ok("alive"));
app.MapGet("/ready", () => Results.Ok("ready"));

app.MapGet("/work", async (IHttpClientFactory clients) =>
{
    int items;
    try
    {
        // The connection goes back to the pool before the downstream call, so a slow downstream never holds one.
        await using var connection = new SqlConnection(connectionString);
        using (var open = activitySource.StartActivity("db connection open (pool)"))
        {
            try { await connection.OpenAsync(); }
            catch (Exception e) { open?.AddException(e); open?.SetStatus(ActivityStatusCode.Error, "connection not obtained"); throw; }
        }
        connectionsInUse.Add(1);
        try
        {
            await using var command = new SqlCommand("SELECT COUNT(*) FROM dbo.Items", connection) { CommandTimeout = 30 };
            items = (int)(await command.ExecuteScalarAsync())!;
        }
        finally { connectionsInUse.Add(-1); }
    }
    catch (InvalidOperationException e) when (e.Message.Contains("pool", StringComparison.OrdinalIgnoreCase))
    {
        return Fail("db_pool_timeout", 503, e, "Database connection pool exhausted: no connection within the timeout");
    }
    catch (SqlException e) { return Fail("db_error", 503, e, "Database query failed"); }

    try
    {
        using var response = await clients.CreateClient("downstream").GetAsync("/data");
        if (!response.IsSuccessStatusCode)
            return Fail("downstream_error", 502, null, $"Downstream returned {(int)response.StatusCode}");
    }
    catch (TaskCanceledException e) { return Fail("downstream_timeout", 504, e, "Downstream timed out"); }
    catch (HttpRequestException e) { return Fail("downstream_error", 502, e, "Downstream unreachable"); }

    return Results.Ok(new { items, host = Environment.MachineName });
});

app.Run();

// One place that records a failure in all three signals: metric (by cause), trace (status and exception) and log.
IResult Fail(string cause, int status, Exception? exception, string message)
{
    failures.Add(1, new KeyValuePair<string, object?>("cause", cause));
    var activity = Activity.Current;
    activity?.SetStatus(ActivityStatusCode.Error, message);
    activity?.SetTag("vehicle.failure.cause", cause);
    if (exception is not null) activity?.AddException(exception);
    log.LogError(exception, "{FailureCause}: {FailureMessage}", cause, message);
    return Results.Problem(message, statusCode: status);
}

static async Task EnsureDatabase(string connectionString, ILogger log)
{
    var master = new SqlConnectionStringBuilder(connectionString) { InitialCatalog = "master", ConnectTimeout = 5 }.ConnectionString;
    for (var attempt = 1; ; attempt++)
    {
        try
        {
            await using var connection = new SqlConnection(master);
            await connection.OpenAsync();
            await new SqlCommand("""
                IF DB_ID('Drill') IS NULL CREATE DATABASE Drill;
                """, connection).ExecuteNonQueryAsync();
            await new SqlCommand("""
                USE Drill;
                IF OBJECT_ID('dbo.Items') IS NULL
                BEGIN
                    CREATE TABLE dbo.Items (Id int IDENTITY PRIMARY KEY, Name nvarchar(50) NOT NULL);
                    INSERT dbo.Items (Name) SELECT TOP (100) CONCAT('item-', ROW_NUMBER() OVER (ORDER BY (SELECT 1))) FROM sys.all_objects;
                END
                """, connection).ExecuteNonQueryAsync();
            log.LogInformation("Database Drill ready");
            return;
        }
        catch (SqlException) when (attempt < 30) { await Task.Delay(2_000); }
    }
}
