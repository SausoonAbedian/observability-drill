// Steady traffic for the dashboard and the drill: a fixed number of requests per second to GET /work,
// started on a timer and not waiting for each other, so a slow service gets the same arrival rate (as real
// users would send) instead of fewer requests. Prints a one-line summary every 10 s. Runs until stopped.
// Adapted from the load generator in project 11 (dotnet-container-k8s-lab), which waits for each response instead.
using System.Diagnostics;

var url = Environment.GetEnvironmentVariable("TARGET_URL") ?? "http://localhost:5012/work";
var rate = int.Parse(Environment.GetEnvironmentVariable("RATE") ?? "20");
using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(30) };
long ok = 0, failed = 0, inFlight = 0;
var clock = Stopwatch.StartNew();
var interval = TimeSpan.FromSeconds(1.0 / rate);
Console.WriteLine($"LoadGen: {rate} requests/s to {url}");

_ = Task.Run(async () =>
{
    while (true)
    {
        await Task.Delay(10_000);
        Console.WriteLine($"{DateTime.UtcNow:HH:mm:ss} ok {Interlocked.Exchange(ref ok, 0)}, failed {Interlocked.Exchange(ref failed, 0)} in the last 10 s; in flight {Interlocked.Read(ref inFlight)}");
    }
});

for (long i = 0; ; i++)
{
    var due = interval * i;
    var wait = due - clock.Elapsed;
    if (wait > TimeSpan.Zero) await Task.Delay(wait);
    _ = Task.Run(async () =>
    {
        Interlocked.Increment(ref inFlight);
        try
        {
            using var response = await http.GetAsync(url);
            Interlocked.Increment(ref response.IsSuccessStatusCode ? ref ok : ref failed);
        }
        catch { Interlocked.Increment(ref failed); }
        finally { Interlocked.Decrement(ref inFlight); }
    });
}
