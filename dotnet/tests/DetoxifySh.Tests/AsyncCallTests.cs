using System.Net;
using System.Text;
using System.Text.Json;
using Xunit;

namespace DetoxifySh.Tests;

/// <summary>Asynchronous calls and their results, against a handler that records what it is sent.</summary>
public sealed class AsyncCallTests
{
    private const string Ok =
        "{\"model\":\"original\",\"scores\":{\"toxicity\":0.1,\"severe_toxicity\":0.1,\"obscene\":0.1,"
        + "\"threat\":0.1,\"insult\":0.1,\"identity_attack\":0.1}}";

    private const string Pending = "{\"id\":\"abc\",\"status\":\"pending\"}";

    /// <summary>Takes a submission, scores anything else posted, and answers a GET with a pending result.</summary>
    private sealed class Recording : HttpMessageHandler
    {
        public List<HttpRequestMessage> Requests { get; } = new();

        /// <summary>The environment each POST named, or "none".</summary>
        public List<string> Sent { get; } = new();

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Requests.Add(request);
            if (request.Method == HttpMethod.Get) return Answer(HttpStatusCode.OK, Pending);

            var body = JsonDocument.Parse(await request.Content!.ReadAsStringAsync(cancellationToken)).RootElement;
            var environment = body.TryGetProperty("environment", out var named) ? named.GetString()! : null;
            Sent.Add(environment ?? "none");
            return environment is null
                ? Answer(HttpStatusCode.OK, Ok)
                : Answer(HttpStatusCode.Accepted, "{\"environment\":\"" + environment + "\",\"id\":\"" + new string('a', 64) + "\",\"status\":\"pending\"}");
        }

        private static HttpResponseMessage Answer(HttpStatusCode status, string body) =>
            new(status) { Content = new StringContent(body, Encoding.UTF8, "application/json") };
    }

    /// <summary>Fails the test if anything is sent.</summary>
    private sealed class Silent : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            throw new InvalidOperationException("nothing should be sent");
    }

    /// <summary>A store that counts what it is asked, and keeps nothing.</summary>
    private sealed class Counting : IDetoxifyCacheStore
    {
        public int Calls;

        public ValueTask<string?> GetAsync(string key, CancellationToken cancellationToken)
        {
            Interlocked.Increment(ref Calls);
            return new ValueTask<string?>((string?)null);
        }

        public ValueTask SetAsync(string key, string value, TimeSpan timeToLive, CancellationToken cancellationToken)
        {
            Interlocked.Increment(ref Calls);
            return default;
        }
    }

    private static DetoxifyClient Client(HttpMessageHandler handler, IDetoxifyCacheStore? store = null) =>
        new(new HttpClient(handler), new DetoxifyOptions { ApiKey = "dtx_test", BaseUrl = "https://api.example.test", CacheStore = store });

    [Fact]
    public async Task SubmitIsNeverAnsweredFromTheCacheAndNeverFillsIt()
    {
        var handler = new Recording();
        using var client = Client(handler);

        // A result in the cache is not an answer to submit: the call must reach the API.
        await client.AnalyzeAsync("hello");
        var submission = await client.SubmitAsync("hello", "production");
        await client.SubmitAsync("hello", "production");
        Assert.Equal(new[] { "none", "production", "production" }, handler.Sent);
        Assert.Equal((new string('a', 64), "pending", "production"), (submission.Id, submission.Status, submission.Environment));

        // And a submission is not a result: analyze of a text only submitted still asks.
        await client.SubmitAsync("another", "production");
        await client.AnalyzeAsync("another");
        Assert.Equal(new[] { "production", "none" }, handler.Sent.Skip(3));
    }

    [Fact]
    public async Task SubmitAndResultsNeverTouchACacheStore()
    {
        var store = new Counting();
        using var client = Client(new Recording(), store);
        await client.SubmitAsync("hello", "production");
        await client.SubmitLargeAsync("hello", "production");
        await client.GetResultAsync("abc");
        Assert.Equal(0, store.Calls);

        // The store is there: analyze asks it and then fills it.
        await client.AnalyzeAsync("hello");
        Assert.Equal(2, store.Calls);
    }

    [Fact]
    public async Task AResultIsFetchedWithAGetAndNoBody()
    {
        var handler = new Recording();
        using var client = Client(handler);

        var result = await client.GetResultAsync("abc");
        Assert.Equal(("abc", AsyncResultStatus.Pending), (result.Id, result.Status));
        Assert.Null(result.Result);
        Assert.Null(result.Error);

        var request = Assert.Single(handler.Requests);
        Assert.Equal(HttpMethod.Get, request.Method);
        Assert.Equal("https://api.example.test/v1/results/abc", request.RequestUri!.AbsoluteUri);
        Assert.Null(request.Content);
        Assert.Equal("Bearer dtx_test", request.Headers.Authorization!.ToString());
    }

    [Theory]
    [InlineData("abc-._~XYZ019", "abc-._~XYZ019")]
    [InlineData("a/b c?é", "a%2Fb%20c%3F%C3%A9")]
    [InlineData("!'()*+,;=:@&$#%[]", "%21%27%28%29%2A%2B%2C%3B%3D%3A%40%26%24%23%25%5B%5D")]
    [InlineData(" €😀", "%C2%A0%E2%82%AC%F0%9F%98%80")]
    public void AnIdIsOneSegmentOfThePath(string id, string segment)
    {
        Assert.Equal(segment, DetoxifyClient.PathSegment(id));
    }

    [Fact]
    public async Task RefusesNoEnvironmentNoTextAndNoIdBeforeSending()
    {
        using var client = Client(new Silent());
        await Assert.ThrowsAsync<ArgumentNullException>(() => client.SubmitAsync("hello", null!));
        await Assert.ThrowsAsync<ArgumentException>(() => client.SubmitAsync("hello", ""));
        await Assert.ThrowsAsync<ArgumentNullException>(() => client.SubmitAsync(null!, "production"));
        await Assert.ThrowsAsync<ArgumentNullException>(() => client.SubmitLargeAsync("hello", null!));
        await Assert.ThrowsAsync<ArgumentException>(() => client.SubmitLargeAsync("hello", ""));
        await Assert.ThrowsAsync<ArgumentNullException>(() => client.SubmitLargeAsync(null!, "production"));
        await Assert.ThrowsAsync<ArgumentException>(() => client.GetResultAsync(""));
        await Assert.ThrowsAsync<ArgumentNullException>(() => client.GetResultAsync(null!));
        await Assert.ThrowsAsync<ArgumentException>(() => client.WaitForResultAsync(""));
        var error = await Assert.ThrowsAsync<DetoxifyException>(() => client.SubmitAsync("hello", "production", new AnalyzeOptions { Model = "" }));
        Assert.Equal("invalid_configuration", error.Code);
    }

    [Fact]
    public async Task StopsWaitingWhenTheCallerCancels()
    {
        using var cancel = new CancellationTokenSource();
        var handler = new Recording();
        using var client = Client(handler);
        client.Delay = (_, _) =>
        {
            cancel.Cancel();
            return Task.CompletedTask;
        };

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => client.WaitForResultAsync("abc", cancellationToken: cancel.Token));
        Assert.Single(handler.Requests);
    }

    [Fact]
    public async Task SaysHowLongItWaitedWhenItGivesUp()
    {
        var handler = new Recording();
        var waits = new List<TimeSpan>();
        using var client = Client(handler);
        client.Delay = (wait, _) =>
        {
            waits.Add(wait);
            return Task.CompletedTask;
        };

        var error = await Assert.ThrowsAsync<DetoxifyException>(() => client.WaitForResultAsync("abc", TimeSpan.FromSeconds(1)));
        Assert.Equal("wait_timeout", error.Code);
        Assert.Null(error.Status);
        Assert.Contains("0.5 seconds", error.Message);
        Assert.Equal(new[] { TimeSpan.FromSeconds(0.5) }, waits);
        Assert.Equal(2, handler.Requests.Count);
    }

    [Fact]
    public async Task WaitsSixtySecondsUnlessTold()
    {
        var waits = new List<double>();
        using var client = Client(new Recording());
        client.Delay = (wait, _) =>
        {
            waits.Add(wait.TotalSeconds);
            return Task.CompletedTask;
        };

        var error = await Assert.ThrowsAsync<DetoxifyException>(() => client.WaitForResultAsync("abc"));
        Assert.Equal("wait_timeout", error.Code);
        Assert.Equal(new[] { 0.5, 1, 2, 4 }, waits.Take(4));
        Assert.All(waits.Skip(4), wait => Assert.Equal(5, wait));
        // 7.5 seconds, then fives: the last wait that fits ends at 57.5.
        Assert.Equal(57.5, waits.Sum());
        Assert.Contains("57.5 seconds", error.Message);
    }
}
