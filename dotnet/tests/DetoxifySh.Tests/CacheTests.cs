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
        "{\"model\":\"detoxify\",\"scores\":{\"toxicity\":0.1,\"severe_toxicity\":0.1,\"obscene\":0.1,"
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

    /// <summary>Answers a request that names textdetox with its one score, and any other with all six; records the bodies.</summary>
    private sealed class Models : HttpMessageHandler
    {
        public List<string> Bodies { get; } = new();

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var body = await request.Content!.ReadAsStringAsync(cancellationToken);
            lock (Bodies) Bodies.Add(body);
            var named = JsonDocument.Parse(body).RootElement.TryGetProperty("model", out var model) ? model.GetString() : null;
            var answer = named == "detoxify" || named is null ? Ok : "{\"model\":\"" + named + "\",\"scores\":{\"toxicity\":0.9}}";
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(answer, Encoding.UTF8, "application/json") };
        }
    }

    [Fact]
    public async Task KeepsEachModelsAnswerForATextApartAndNoModelsWithTheDefaults()
    {
        var handler = new Models();
        var client = new DetoxifyClient(new HttpClient(handler), new DetoxifyOptions { ApiKey = null });

        for (var round = 0; round < 2; round++)
        {
            Assert.Equal("detoxify", (await client.AnalyzeAsync("hi")).Model);
            var one = await client.AnalyzeAsync("hi", new AnalyzeOptions { Model = "textdetox" });
            Assert.Equal(new Scores(0.9), one.Scores);
            Assert.Null(one.Scores.Insult);
            // The default model named is no model named: answered from memory both times.
            Assert.NotNull((await client.AnalyzeAsync("hi", new AnalyzeOptions { Model = "detoxify" })).Scores.IdentityAttack);
        }
        // A text that looks like a model and a text is still only a text.
        await client.AnalyzeAsync("9:textdetoxhi");
        await client.AnalyzeAsync("8:detoxifyhi");

        Assert.Equal(
            new[]
            {
                "{\"text\":\"hi\"}",
                "{\"text\":\"hi\",\"model\":\"textdetox\"}",
                "{\"text\":\"9:textdetoxhi\"}",
                "{\"text\":\"8:detoxifyhi\"}",
            },
            handler.Bodies);
    }

    [Fact]
    public async Task TakesAModelForEveryCallWhichACallMayReplaceAndRefusesOneThatIsNotAName()
    {
        var handler = new Models();
        var client = new DetoxifyClient(new HttpClient(handler), new DetoxifyOptions { ApiKey = null, Cache = null, Model = "textdetox" });

        Assert.Equal("textdetox", client.Model);
        await client.AnalyzeAsync("hi");
        await client.AnalyzeAsync("hi", new AnalyzeOptions { Model = "another" });
        // Options that name no model leave the client's in force.
        await client.AnalyzeSegmentsAsync("hi", new AnalyzeOptions());
        await client.AnalyzeSegmentsAsync("hi", null);
        Assert.Equal(
            new string?[] { "textdetox", "another", "textdetox", "textdetox" },
            handler.Bodies.Select(body => JsonDocument.Parse(body).RootElement.GetProperty("model").GetString()));

        Assert.Equal("invalid_configuration", Assert.Throws<DetoxifyException>(() => new DetoxifyClient(new DetoxifyOptions { ApiKey = null, Model = "" })).Code);
        var refused = await Assert.ThrowsAsync<DetoxifyException>(() => client.AnalyzeAsync("hi", new AnalyzeOptions { Model = "" }));
        Assert.Equal("invalid_configuration", refused.Code);
        Assert.Equal(4, handler.Bodies.Count);
    }

    [Fact]
    public async Task AddDetoxifyBindsTheModelFromConfiguration()
    {
        var handler = new Recording();
        using var provider = Provider(handler, new Dictionary<string, string?> { ["Detoxify:ApiKey"] = "", ["Detoxify:Model"] = "textdetox" });
        Assert.Equal("textdetox", provider.GetRequiredService<DetoxifyClient>().Model);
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
