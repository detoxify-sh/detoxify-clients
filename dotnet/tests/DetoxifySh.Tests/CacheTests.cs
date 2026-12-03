using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace DetoxifySh.Tests;

/// <summary>The client's cache, against a handler that records the texts it is sent.</summary>
public sealed class CacheTests
{
    private const string Ok =
        "{\"model\":\"original\",\"scores\":{\"toxicity\":0.1,\"severe_toxicity\":0.1,\"obscene\":0.1,"
        + "\"threat\":0.1,\"insult\":0.1,\"identity_attack\":0.1}}";

    private const string Invalid = "{\"error\":{\"code\":\"invalid_request\",\"message\":\"No.\"}}";

    /// <summary>Answers with the given statuses in turn, the last repeating.</summary>
    private sealed class Recording : HttpMessageHandler
    {
        private readonly HttpStatusCode[] _statuses;

        public Recording(params HttpStatusCode[] statuses) => _statuses = statuses.Length > 0 ? statuses : new[] { HttpStatusCode.OK };

        public List<string> Texts { get; } = new();

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var body = await request.Content!.ReadAsStringAsync(cancellationToken);
            lock (Texts) Texts.Add(JsonDocument.Parse(body).RootElement.GetProperty("text").GetString()!);
            var status = _statuses[Math.Min(Texts.Count, _statuses.Length) - 1];
            return new HttpResponseMessage(status)
            {
                Content = new StringContent(status == HttpStatusCode.OK ? Ok : Invalid, Encoding.UTF8, "application/json"),
            };
        }
    }

    private static DetoxifyClient Client(Recording handler, DetoxifyCacheOptions? cache) =>
        new(new HttpClient(handler), new DetoxifyOptions { ApiKey = null, Cache = cache });

    private static DetoxifyClient Client(Recording handler) =>
        new(new HttpClient(handler), new DetoxifyOptions { ApiKey = null });

    [Fact]
    public async Task AnswersTheSameTextAgainFromMemoryByDefault()
    {
        var handler = new Recording();
        var client = Client(handler);
        var first = await client.AnalyzeAsync("hi");
        Assert.Same(first, await client.AnalyzeAsync("hi"));
        Assert.Equal(new[] { "hi" }, handler.Texts);
    }

    [Fact]
    public async Task CallsTheApiForADifferentText()
    {
        var handler = new Recording();
        var client = Client(handler);
        foreach (var text in new[] { "hi", "hi ", "Hi" }) await client.AnalyzeAsync(text);
        Assert.Equal(new[] { "hi", "hi ", "Hi" }, handler.Texts);
    }

    [Fact]
    public async Task DoesNotKeepAnError()
    {
        var handler = new Recording(HttpStatusCode.BadRequest, HttpStatusCode.OK);
        var client = Client(handler);
        await Assert.ThrowsAsync<InvalidRequestException>(() => client.AnalyzeAsync("hi"));
        await client.AnalyzeAsync("hi");
        await client.AnalyzeAsync("hi");
        Assert.Equal(new[] { "hi", "hi" }, handler.Texts);
    }

    [Fact]
    public async Task IsOffWithNullOrMaxSize0()
    {
        foreach (var cache in new[] { null, new DetoxifyCacheOptions { MaxSize = 0 } })
        {
            var handler = new Recording();
            var client = Client(handler, cache);
            await client.AnalyzeAsync("hi");
            await client.AnalyzeAsync("hi");
            Assert.Equal(new[] { "hi", "hi" }, handler.Texts);
        }
    }

    [Fact]
    public async Task FollowsTheSizeAndAgeItIsGiven()
    {
        var now = TimeSpan.Zero;
        var handler = new Recording();
        var options = new DetoxifyCacheOptions { MaxSize = 1, MaxAge = TimeSpan.FromSeconds(1) };
        var client = new DetoxifyClient(
            new HttpClient(handler),
            Microsoft.Extensions.Options.Options.Create(new DetoxifyOptions { ApiKey = null }),
            new DetoxifyResultCache(options, () => now));
        await client.AnalyzeAsync("a");
        await client.AnalyzeAsync("b");
        await client.AnalyzeAsync("a");
        now = TimeSpan.FromMilliseconds(999);
        await client.AnalyzeAsync("a");
        now = TimeSpan.FromSeconds(1);
        await client.AnalyzeAsync("a");
        Assert.Equal(new[] { "a", "b", "a", "a" }, handler.Texts);
    }

    [Fact]
    public void RefusesSettingsThatMakeNoSenseWhenTheClientIsMade()
    {
        Assert.Throws<ArgumentOutOfRangeException>(() =>
            new DetoxifyClient(new DetoxifyOptions { Cache = new DetoxifyCacheOptions { MaxSize = -1 } }));
    }

    private static ServiceProvider Provider(Recording handler, Dictionary<string, string?> settings)
    {
        var configuration = new ConfigurationBuilder().AddInMemoryCollection(settings).Build();
        var services = new ServiceCollection();
        services.AddDetoxify(configuration.GetSection("Detoxify")).ConfigurePrimaryHttpMessageHandler(() => handler);
        return services.BuildServiceProvider();
    }

    [Fact]
    public async Task ClientsFromAddDetoxifyShareOneCache()
    {
        var handler = new Recording();
        using var provider = Provider(handler, new Dictionary<string, string?> { ["Detoxify:ApiKey"] = "" });
        var first = provider.GetRequiredService<DetoxifyClient>();
        var second = provider.GetRequiredService<IDetoxifyClient>();
        Assert.NotSame(first, second);
        await first.AnalyzeAsync("hi");
        await second.AnalyzeAsync("hi");
        Assert.Equal(new[] { "hi" }, handler.Texts);
    }

    [Fact]
    public async Task AddDetoxifyBindsTheCacheFromConfiguration()
    {
        var handler = new Recording();
        using var provider = Provider(handler, new Dictionary<string, string?>
        {
            ["Detoxify:ApiKey"] = "",
            ["Detoxify:Cache:MaxSize"] = "0",
            ["Detoxify:Cache:MaxAge"] = "00:10:00",
        });
        Assert.Equal(TimeSpan.FromMinutes(10), provider.GetRequiredService<Microsoft.Extensions.Options.IOptions<DetoxifyOptions>>().Value.Cache!.MaxAge);
        await provider.GetRequiredService<DetoxifyClient>().AnalyzeAsync("hi");
        await provider.GetRequiredService<DetoxifyClient>().AnalyzeAsync("hi");
        Assert.Equal(new[] { "hi", "hi" }, handler.Texts);
    }
}
