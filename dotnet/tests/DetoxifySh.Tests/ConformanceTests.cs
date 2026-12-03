using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text.Json;
using System.Text.RegularExpressions;
using Xunit;

namespace DetoxifySh.Tests;

/// <summary>The shared conformance server (Node), started once, or the one DETOXIFY_CONFORMANCE_URL names.</summary>
public sealed class ConformanceServer : IDisposable
{
    public static readonly string Directory = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "../../../../../../conformance"));
    private readonly Process? _process;

    public ConformanceServer()
    {
        var given = Environment.GetEnvironmentVariable("DETOXIFY_CONFORMANCE_URL");
        if (!string.IsNullOrEmpty(given))
        {
            Url = given;
            return;
        }
        _process = Process.Start(new ProcessStartInfo("node", Path.Combine(Directory, "server.mjs")) { RedirectStandardOutput = true })!;
        Url = _process.StandardOutput.ReadLine()!.Trim();
    }

    public string Url { get; }

    public void Dispose()
    {
        _process?.Kill();
        _process?.Dispose();
    }
}

/// <summary>
/// Plays every case in conformance/cases.json against this client. The rules for a runner
/// are at the top of that file.
/// </summary>
public sealed class ConformanceTests : IClassFixture<ConformanceServer>
{
    private static readonly JsonElement All = JsonDocument.Parse(File.ReadAllText(Path.Combine(ConformanceServer.Directory, "cases.json"))).RootElement;
    private static readonly HttpClient Http = new();
    private readonly ConformanceServer _server;

    public ConformanceTests(ConformanceServer server) => _server = server;

    public static IEnumerable<object[]> Cases() =>
        All.GetProperty("cases").EnumerateArray().Select(entry => new object[] { entry.GetProperty("name").GetString()! });

    private static int ClosedPort()
    {
        var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var port = ((IPEndPoint)listener.LocalEndpoint).Port;
        listener.Stop();
        return port;
    }

    private static object? Plain(JsonElement element) => element.ValueKind switch
    {
        JsonValueKind.Null => null,
        JsonValueKind.String => element.GetString(),
        JsonValueKind.Number => element.GetDouble(),
        JsonValueKind.Array => element.EnumerateArray().Select(Plain).ToList(),
        _ => element.GetRawText(),
    };

    [Theory]
    [MemberData(nameof(Cases))]
    public async Task Case(string name)
    {
        var entry = All.GetProperty("cases").EnumerateArray().First(candidate => candidate.GetProperty("name").GetString() == name);
        var client = entry.GetProperty("client");
        var expect = entry.GetProperty("expect");
        var apiKey = All.GetProperty("apiKey").GetString()!;
        await Http.DeleteAsync($"{_server.Url}/_requests/{name}");

        var saved = Environment.GetEnvironmentVariable("DETOXIFY_API_KEY");
        Environment.SetEnvironmentVariable("DETOXIFY_API_KEY", entry.TryGetProperty("env", out var env) && env.TryGetProperty("DETOXIFY_API_KEY", out var key) ? key.GetString() : null);
        DetoxifyOptions options;
        try
        {
            options = new DetoxifyOptions();
        }
        finally
        {
            Environment.SetEnvironmentVariable("DETOXIFY_API_KEY", saved);
        }
        options.BaseUrl = entry.TryGetProperty("connect", out _) ? $"http://127.0.0.1:{ClosedPort()}" : $"{_server.Url}/case/{name}";
        if (client.TryGetProperty("apiKey", out var given)) options.ApiKey = given.GetString();
        if (client.TryGetProperty("maxRetries", out var retries)) options.MaxRetries = retries.GetInt32();
        if (client.TryGetProperty("timeoutMs", out var timeout)) options.Timeout = TimeSpan.FromMilliseconds(timeout.GetDouble());

        var delays = new List<double>();
        using var detoxify = new DetoxifyClient(options)
        {
            Delay = (delay, _) =>
            {
                delays.Add(delay.TotalSeconds);
                return Task.CompletedTask;
            },
        };

        AnalyzeResult? result = null;
        DetoxifyException? error = null;
        try
        {
            result = await detoxify.AnalyzeAsync(entry.GetProperty("text").GetString()!);
        }
        catch (DetoxifyException caught)
        {
            error = caught;
        }

        if (expect.TryGetProperty("result", out var wantResult))
        {
            Assert.Null(error);
            var scores = wantResult.GetProperty("scores");
            Assert.Equal(wantResult.GetProperty("model").GetString(), result!.Model);
            Assert.Equal(
                new Scores(
                    scores.GetProperty("toxicity").GetDouble(),
                    scores.GetProperty("severe_toxicity").GetDouble(),
                    scores.GetProperty("obscene").GetDouble(),
                    scores.GetProperty("threat").GetDouble(),
                    scores.GetProperty("insult").GetDouble(),
                    scores.GetProperty("identity_attack").GetDouble()),
                result.Scores);
        }
        else
        {
            var want = expect.GetProperty("error");
            Assert.NotNull(error);
            Assert.Equal(Regex.Replace(want.GetProperty("class").GetString()!, "Error$", "Exception"), error!.GetType().Name);
            Assert.Equal(Plain(want.GetProperty("code")), error.Code);
            Assert.Equal(Plain(want.GetProperty("status")), error.Status is int status ? (double)status : null);
            Assert.Equal(Plain(want.GetProperty("helpUrl")), error.HelpUrl);
            Assert.Equal(Plain(want.GetProperty("retryAfter")), error.RetryAfter is int seconds ? (double)seconds : null);
            var wantDetails = want.GetProperty("details");
            if (wantDetails.ValueKind == JsonValueKind.Null)
            {
                Assert.Null(error.Details);
            }
            else
            {
                Assert.Equal(
                    wantDetails.EnumerateArray().Select(detail => (detail.GetProperty("path").GetString(), detail.GetProperty("message").GetString())),
                    error.Details!.Select(detail => ((string?)detail.Path, (string?)detail.Message)));
            }
            if (want.TryGetProperty("message", out var message)) Assert.Equal(message.GetString(), error.Message);
            Assert.DoesNotContain(apiKey, error.ToString());
        }

        var planned = expect.TryGetProperty("delays", out var plannedDelays) ? plannedDelays.EnumerateArray().ToList() : new List<JsonElement>();
        Assert.Equal(planned.Count, delays.Count);
        for (var retry = 0; retry < planned.Count; retry++)
        {
            if (planned[retry].ValueKind == JsonValueKind.String)
            {
                Assert.InRange(delays[retry], 0.25 * Math.Pow(2, retry), 0.75 * Math.Pow(2, retry));
            }
            else
            {
                Assert.Equal(planned[retry].GetDouble(), delays[retry], 9);
            }
        }

        var requests = JsonDocument.Parse(await Http.GetStringAsync($"{_server.Url}/_requests/{name}")).RootElement.EnumerateArray().ToList();
        if (expect.GetProperty("attempts").ValueKind != JsonValueKind.Null) Assert.Equal(expect.GetProperty("attempts").GetInt32(), requests.Count);
        var userAgent = new Regex(All.GetProperty("userAgent").GetString()!);
        foreach (var request in requests)
        {
            var headers = request.GetProperty("headers");
            Assert.Equal("POST", request.GetProperty("method").GetString());
            Assert.Equal("/v1/analyze", request.GetProperty("path").GetString());
            Assert.StartsWith("application/json", headers.GetProperty("content-type").GetString());
            Assert.Matches(userAgent, headers.GetProperty("user-agent").GetString());
            var body = JsonDocument.Parse(request.GetProperty("body").GetString()!).RootElement;
            Assert.Equal(JsonValueKind.Object, body.ValueKind);
            Assert.Equal(1, body.EnumerateObject().Count());
            Assert.Equal(entry.GetProperty("text").GetString(), body.GetProperty("text").GetString());
        }
        if (expect.TryGetProperty("request", out var wantRequest) && wantRequest.TryGetProperty("authorization", out var authorization))
        {
            var headers = requests[0].GetProperty("headers");
            Assert.Equal(authorization.GetString(), headers.TryGetProperty("authorization", out var sent) ? sent.GetString() : null);
        }
    }
}
