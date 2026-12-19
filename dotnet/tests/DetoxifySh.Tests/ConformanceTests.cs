using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text.Json;
using System.Text.Json.Nodes;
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
/// The tests that set DETOXIFY_API_KEY. The environment is the whole process's, so they run one
/// after another.
/// </summary>
[CollectionDefinition(Name)]
public sealed class EnvironmentCollection
{
    public const string Name = "environment";
}

/// <summary>
/// Plays every case in conformance/cases.json against this client. The rules for a runner
/// are at the top of that file.
/// </summary>
[Collection(EnvironmentCollection.Name)]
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

    private static Scores ScoresOf(JsonElement result)
    {
        var scores = result.GetProperty("scores");
        // A score the expected result does not list must be absent: null.
        double? Score(string name) => scores.TryGetProperty(name, out var score) ? score.GetDouble() : null;
        return new Scores(
            scores.GetProperty("toxicity").GetDouble(),
            Score("severe_toxicity"),
            Score("obscene"),
            Score("threat"),
            Score("insult"),
            Score("identity_attack"),
            Score("sexual_explicit"));
    }

    /// <summary>A case's text: its <c>text</c>, then each of its <c>repeat</c> runs.</summary>
    private static string TextOf(JsonElement entry)
    {
        var text = new System.Text.StringBuilder(entry.GetProperty("text").GetString()!);
        if (entry.TryGetProperty("repeat", out var repeat))
        {
            foreach (var run in repeat.EnumerateArray())
            {
                text.Insert(text.Length, run.GetProperty("unit").GetString()!, run.GetProperty("times").GetInt32());
            }
        }
        return text.ToString();
    }

    /// <summary>A mint's <c>params</c>, as the options the client takes.</summary>
    private static PublishableKeyOptions ParamsOf(JsonElement given) => new()
    {
        ExpiresIn = given.TryGetProperty("expiresIn", out var expiresIn) ? TimeSpan.FromSeconds(expiresIn.GetDouble()) : null,
        AllowedOrigins = given.TryGetProperty("allowedOrigins", out var origins) ? origins.EnumerateArray().Select(origin => origin.GetString()!).ToList() : null,
        DeviceKey = given.TryGetProperty("deviceKey", out var deviceKey) ? deviceKey.GetString() : null,
        MaxUnits = given.TryGetProperty("maxUnits", out var maxUnits) ? maxUnits.GetInt64() : null,
        Label = given.TryGetProperty("label", out var label) ? label.GetString() : null,
    };

    [Fact]
    public void CarriesTheApisLongestText()
    {
        Assert.Equal(DetoxifyClient.MaxTextLength, All.GetProperty("maxTextLength").GetInt32());
        Assert.Equal(
            All.GetProperty("maxTextLengths").EnumerateObject().OrderBy(model => model.Name, StringComparer.Ordinal).Select(model => (model.Name, model.Value.GetInt32())),
            DetoxifyClient.MaxTextLengths.OrderBy(model => model.Key, StringComparer.Ordinal).Select(model => (model.Key, model.Value)));
    }

    [Theory]
    [MemberData(nameof(Cases))]
    public async Task Case(string name)
    {
        var entry = All.GetProperty("cases").EnumerateArray().First(candidate => candidate.GetProperty("name").GetString() == name);
        var client = entry.GetProperty("client");
        var expect = entry.GetProperty("expect");
        var apiKey = All.GetProperty("apiKey").GetString()!;
        await Http.DeleteAsync($"{_server.Url}/_requests/{name}");

        // Every key the case uses: none may appear in an error.
        var keys = client.TryGetProperty("publishableKeys", out var listed) ? listed.EnumerateArray().Select(key => key.GetString()!).ToList() : null;
        var secrets = new List<string> { apiKey };
        if (client.TryGetProperty("publishableKey", out var fixedKey)) secrets.Add(fixedKey.GetString()!);
        if (keys is not null) secrets.AddRange(keys);
        var keyFetches = 0;
        using var deviceKey = client.TryGetProperty("deviceKey", out var device) && device.GetBoolean() ? DeviceKey.Create() : null;

        var delays = new List<double>();
        var text = entry.TryGetProperty("text", out _) ? TextOf(entry) : "";
        var method = entry.TryGetProperty("method", out var named) ? named.GetString() : "analyze";
        var clientModel = client.TryGetProperty("model", out var ofClient) ? ofClient.GetString() : null;
        var callModel = entry.TryGetProperty("call", out var call) && call.TryGetProperty("model", out var ofCall) ? ofCall.GetString() : null;
        // A case with nothing to say about the call uses the methods that take no options.
        var callOptions = callModel is null ? null : new AnalyzeOptions { Model = callModel };
        IReadOnlyList<AnalyzeResult>? results = null;
        PublishableKey? minted = null;
        IReadOnlyList<Submission>? submissions = null;
        AsyncResult? asyncResult = null;
        var environment = entry.TryGetProperty("environment", out var ofEnvironment) ? ofEnvironment.GetString()! : "";
        var id = entry.TryGetProperty("id", out var ofId) ? ofId.GetString()! : "";
        var submitting = method == "submit" || method == "submitLarge";
        var fetching = method == "getResult" || method == "waitForResult";
        DetoxifyException? error = null;

        // Making the client is part of the case: a setup the client refuses is its outcome.
        DetoxifyClient? made = null;
        var saved = Environment.GetEnvironmentVariable("DETOXIFY_API_KEY");
        Environment.SetEnvironmentVariable("DETOXIFY_API_KEY", entry.TryGetProperty("env", out var env) && env.TryGetProperty("DETOXIFY_API_KEY", out var key) ? key.GetString() : null);
        try
        {
            var options = new DetoxifyOptions
            {
                BaseUrl = entry.TryGetProperty("connect", out _) ? $"http://127.0.0.1:{ClosedPort()}" : $"{_server.Url}/case/{name}",
            };
            if (client.TryGetProperty("mode", out var mode)) options.Mode = mode.GetString() == "client" ? DetoxifyMode.Client : DetoxifyMode.Server;
            if (client.TryGetProperty("apiKey", out var given)) options.ApiKey = given.GetString();
            if (fixedKey.ValueKind == JsonValueKind.String) options.PublishableKey = fixedKey.GetString();
            if (keys is not null) options.PublishableKeyProvider = _ => Task.FromResult(keys[Math.Min(keyFetches++, keys.Count - 1)]);
            options.DeviceKey = deviceKey;
            options.Model = clientModel;
            if (client.TryGetProperty("maxRetries", out var retries)) options.MaxRetries = retries.GetInt32();
            if (client.TryGetProperty("timeoutMs", out var timeout)) options.Timeout = TimeSpan.FromMilliseconds(timeout.GetDouble());
            if (client.TryGetProperty("splitLongTexts", out var split)) options.SplitLongTexts = split.GetBoolean();

            made = new DetoxifyClient(options)
            {
                Delay = (delay, _) =>
                {
                    delays.Add(delay.TotalSeconds);
                    return Task.CompletedTask;
                },
            };
        }
        catch (DetoxifyException caught)
        {
            error = caught;
        }
        finally
        {
            // The environment is the whole process's, so it is changed only while the client reads it.
            Environment.SetEnvironmentVariable("DETOXIFY_API_KEY", saved);
        }

        using var detoxify = made;
        try
        {
            if (detoxify is null)
            {
                // Refused when it was made.
            }
            else if (method == "createPublishableKey") minted = await detoxify.CreatePublishableKeyAsync(ParamsOf(entry.GetProperty("params")));
            else if (method == "submit") submissions = new[] { await detoxify.SubmitAsync(text, environment, callOptions) };
            else if (method == "submitLarge") submissions = await detoxify.SubmitLargeAsync(text, environment, callOptions);
            else if (method == "getResult") asyncResult = await detoxify.GetResultAsync(id);
            else if (method == "waitForResult")
            {
                asyncResult = await detoxify.WaitForResultAsync(
                    id, entry.TryGetProperty("waitTimeoutMs", out var waitTimeout) ? TimeSpan.FromMilliseconds(waitTimeout.GetDouble()) : null);
            }
            else if (method == "analyzeSegments") results = callOptions is null ? await detoxify.AnalyzeSegmentsAsync(text) : await detoxify.AnalyzeSegmentsAsync(text, callOptions);
            else results = new[] { callOptions is null ? await detoxify.AnalyzeAsync(text) : await detoxify.AnalyzeAsync(text, callOptions) };
        }
        catch (DetoxifyException caught)
        {
            error = caught;
        }

        if (expect.TryGetProperty("publishableKey", out var wantKey))
        {
            Assert.Null(error);
            Assert.Equal(wantKey.GetProperty("id").GetString(), minted!.Id);
            Assert.Equal(wantKey.GetProperty("key").GetString(), minted.Key);
            Assert.Equal(wantKey.GetProperty("expiresAt").GetString(), minted.ExpiresAt);
            Assert.Equal(
                wantKey.GetProperty("allowedOrigins").ValueKind == JsonValueKind.Null ? null : wantKey.GetProperty("allowedOrigins").EnumerateArray().Select(origin => origin.GetString()!).ToList(),
                minted.AllowedOrigins);
            Assert.Equal(wantKey.GetProperty("deviceKey").GetString(), minted.DeviceKey);
            Assert.Equal(wantKey.GetProperty("maxUnits").ValueKind == JsonValueKind.Null ? null : wantKey.GetProperty("maxUnits").GetInt64(), minted.MaxUnits);
            Assert.Equal(wantKey.GetProperty("label").GetString(), minted.Label);
        }
        else if (expect.TryGetProperty("submissions", out var wantSubmissions) || expect.TryGetProperty("submission", out _))
        {
            // submit's one submission is compared as a list of one, so both methods are checked alike.
            var wanted = method == "submitLarge" ? wantSubmissions.EnumerateArray().ToList() : new List<JsonElement> { expect.GetProperty("submission") };
            Assert.Null(error);
            Assert.Equal(
                wanted.Select(want => (want.GetProperty("id").GetString(), want.GetProperty("status").GetString(), want.GetProperty("environment").GetString())),
                submissions!.Select(submission => ((string?)submission.Id, (string?)submission.Status, (string?)submission.Environment)));
        }
        else if (expect.TryGetProperty("asyncResult", out var wantAsync))
        {
            Assert.Null(error);
            Assert.Equal(wantAsync.GetProperty("id").GetString(), asyncResult!.Id);
            Assert.Equal(wantAsync.GetProperty("status").GetString(), asyncResult.Status.ToString().ToLowerInvariant());
            // What the expected result does not list must be absent: null.
            if (wantAsync.TryGetProperty("result", out var wantScored))
            {
                Assert.Equal(wantScored.GetProperty("model").GetString(), asyncResult.Result!.Model);
                Assert.Equal(ScoresOf(wantScored), asyncResult.Result.Scores);
            }
            else
            {
                Assert.Null(asyncResult.Result);
            }
            if (wantAsync.TryGetProperty("error", out var wantFailure))
            {
                Assert.Equal(wantFailure.GetProperty("code").GetString(), asyncResult.Error!.Code);
                Assert.Equal(wantFailure.GetProperty("message").GetString(), asyncResult.Error.Message);
            }
            else
            {
                Assert.Null(asyncResult.Error);
            }
        }
        else if (expect.TryGetProperty("results", out var wantResults) || expect.TryGetProperty("result", out _))
        {
            // analyze's one result is compared as a list of one, so both methods are checked alike.
            var wanted = method == "analyzeSegments" ? wantResults.EnumerateArray().ToList() : new List<JsonElement> { expect.GetProperty("result") };
            Assert.Null(error);
            Assert.Equal(wanted.Select(want => want.GetProperty("model").GetString()), results!.Select(result => result.Model));
            Assert.Equal(wanted.Select(ScoresOf), results!.Select(result => result.Scores));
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
            Assert.All(secrets, secret => Assert.DoesNotContain(secret, error.ToString()));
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
        if (expect.TryGetProperty("keyFetches", out var fetches)) Assert.Equal(fetches.GetInt32(), keyFetches);
        if (expect.TryGetProperty("authorizations", out var authorizations))
        {
            Assert.Equal(
                authorizations.EnumerateArray().Select(header => header.GetString()),
                requests.Select(request => request.GetProperty("headers").TryGetProperty("authorization", out var header) ? header.GetString() : null));
        }

        if (expect.TryGetProperty("deviceProofs", out var deviceProofs))
        {
            Assert.Equal(deviceProofs.GetInt32(), requests.Count);
            var ids = new HashSet<string>();
            foreach (var request in requests)
            {
                var proof = request.GetProperty("deviceProof");
                Assert.Equal(JsonValueKind.Null, proof.GetProperty("problem").ValueKind);
                Assert.True(proof.GetProperty("valid").GetBoolean());
                Assert.Equal(deviceKey!.Thumbprint, proof.GetProperty("thumbprint").GetString());
                Assert.True(ids.Add(proof.GetProperty("jti").GetString()!));
            }
        }
        else
        {
            Assert.All(requests, request => Assert.False(request.GetProperty("headers").TryGetProperty("dpop", out _)));
        }

        var texts = new List<string>();
        var models = new List<string?>();
        // The model in force: the call's, else the client's, else none, and then none is sent.
        var model = callModel ?? clientModel;
        foreach (var request in requests)
        {
            var headers = request.GetProperty("headers");
            if (fetching)
            {
                // A GET for the id as one segment of the path, with the key, and nothing in a body.
                Assert.Equal("GET", request.GetProperty("method").GetString());
                Assert.Equal(
                    expect.TryGetProperty("request", out var fetch) && fetch.TryGetProperty("path", out var path) ? path.GetString() : $"/v1/results/{id}",
                    request.GetProperty("path").GetString());
                Assert.Equal("", request.GetProperty("body").GetString());
                Assert.False(headers.TryGetProperty("content-type", out _));
                Assert.Matches(userAgent, headers.GetProperty("user-agent").GetString());
                continue;
            }
            Assert.Equal("POST", request.GetProperty("method").GetString());
            Assert.Equal(method == "createPublishableKey" ? "/v1/publishable-keys" : "/v1/analyze", request.GetProperty("path").GetString());
            Assert.StartsWith("application/json", headers.GetProperty("content-type").GetString());
            Assert.Matches(userAgent, headers.GetProperty("user-agent").GetString());
            var body = JsonDocument.Parse(request.GetProperty("body").GetString()!).RootElement;
            Assert.Equal(JsonValueKind.Object, body.ValueKind);
            if (method == "createPublishableKey")
            {
                var wantBody = expect.TryGetProperty("request", out var stated) && stated.TryGetProperty("body", out var statedBody) ? statedBody.GetRawText() : "{}";
                // JsonNode's comparison, because JsonElement's own is newer than the oldest runtime these tests run on.
                Assert.True(JsonNode.DeepEquals(JsonNode.Parse(wantBody), JsonNode.Parse(body.GetRawText())), $"body was {body.GetRawText()}");
                continue;
            }
            // An environment is sent by submit, the one the call named, and by nothing else.
            var fields = new List<string> { "text" };
            if (model is not null) fields.Add("model");
            if (submitting) fields.Add("environment");
            Assert.Equal(fields, body.EnumerateObject().Select(field => field.Name));
            if (submitting) Assert.Equal(environment, body.GetProperty("environment").GetString());
            if (requests.IndexOf(request) == 0 && expect.TryGetProperty("request", out var first) && first.TryGetProperty("body", out var firstBody))
            {
                Assert.True(JsonNode.DeepEquals(JsonNode.Parse(firstBody.GetRawText()), JsonNode.Parse(body.GetRawText())), $"body was {body.GetRawText()}");
            }
            texts.Add(body.GetProperty("text").GetString()!);
            models.Add(body.TryGetProperty("model", out var sentModel) ? sentModel.GetString() : null);
        }
        if (method != "createPublishableKey" && !fetching)
        {
            Assert.Equal(
                expect.TryGetProperty("models", out var wantModels) ? wantModels.EnumerateArray().Select(wanted => wanted.GetString()) : requests.Select(_ => model),
                models);
        }
        if (method == "createPublishableKey" || fetching)
        {
            // A mint has no text to compare, and neither has a result fetched by its id.
        }
        else if (expect.TryGetProperty("segments", out var segments))
        {
            Assert.Equal(segments.EnumerateArray().Select(length => length.GetInt32()), texts.Select(segment => segment.Length));
            Assert.StartsWith(string.Concat(texts), text, StringComparison.Ordinal);
        }
        else
        {
            Assert.All(texts, segment => Assert.Equal(text, segment));
        }
        if (expect.TryGetProperty("request", out var wantRequest) && wantRequest.TryGetProperty("authorization", out var authorization))
        {
            var headers = requests[0].GetProperty("headers");
            Assert.Equal(authorization.GetString(), headers.TryGetProperty("authorization", out var sent) ? sent.GetString() : null);
        }
    }
}
