// Downstream stub for the drill: GET /data answers normally, with 500, or after 3 s, depending on the mode set
// with POST /mode/{normal|error|slow}. Traced too, so a trace shows both sides of the call.
using OpenTelemetry.Exporter;
using OpenTelemetry.Resources;
using OpenTelemetry.Trace;

var builder = WebApplication.CreateBuilder(args);
builder.Logging.ClearProviders();
builder.Logging.AddJsonConsole(o => { o.IncludeScopes = true; o.UseUtcTimestamp = true; o.TimestampFormat = "yyyy-MM-ddTHH:mm:ss.fffZ "; });
builder.Services.AddOpenTelemetry()
    .ConfigureResource(r => r.AddService("downstream-stub"))
    .WithTracing(t => t
        .AddAspNetCoreInstrumentation(o => o.Filter = ctx => ctx.Request.Path == "/data")
        .AddOtlpExporter(o => { o.Endpoint = new Uri(builder.Configuration["OTLP_TRACES"] ?? "http://localhost:4318/v1/traces"); o.Protocol = OtlpExportProtocol.HttpProtobuf; }));
var app = builder.Build();

var mode = "normal";
var slow = TimeSpan.FromSeconds(3);

app.MapGet("/data", async () =>
{
    switch (mode)
    {
        case "error": return Results.Problem("injected failure", statusCode: 500);
        case "slow": await Task.Delay(slow); return Results.Ok(new { value = 42, mode });
        default: return Results.Ok(new { value = 42, mode });
    }
});
app.MapGet("/mode", () => Results.Ok(new { mode }));
app.MapPost("/mode/{newMode}", (string newMode) =>
{
    if (newMode is not ("normal" or "error" or "slow")) return Results.BadRequest("mode must be normal, error or slow");
    app.Logger.LogWarning("Mode changed from {OldMode} to {NewMode}", mode, newMode);
    mode = newMode;
    return Results.Ok(new { mode });
});
app.MapGet("/health", () => Results.Ok("alive"));
app.Run();
