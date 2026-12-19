using System.Globalization;
using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace DetoxifySh.Tests;

/// <summary>How a long text is cut into segments.</summary>
public sealed class SegmentsTests
{
    private static string Repeat(string unit, int times) => new StringBuilder().Insert(0, unit, times).ToString();

    [Fact]
    public void LeavesATextThatFitsAloneWhateverIsInIt()
    {
        foreach (var text in new[] { "", "hi", "   ", new string('a', DetoxifyClient.MaxTextLength) })
        {
            Assert.Equal(new[] { text }, Segments.Of(text));
        }
    }

    [Fact]
    public void CutsAfterTheLastSentenceThatFitsThenAfterTheLastWordThenAtTheLimit()
    {
        Assert.Equal(
            new[] { "One two.", " Three four!", " Five six?", " Seven" },
            Segments.Of("One two. Three four! Five six? Seven", 12));
        Assert.Equal(new[] { "alpha beta ", "gamma delta" }, Segments.Of("alpha beta gamma delta", 12));
        Assert.Equal(new[] { "abcd", "efgh", "ij" }, Segments.Of("abcdefghij", 4));
    }

    [Fact]
    public void DoesNotTakeAFullStopInsideAWordOrNumberForASentencesEnd()
    {
        Assert.Equal(new[] { "v1.2.3 costs ", "4.50 today ok" }, Segments.Of("v1.2.3 costs 4.50 today ok", 16));
    }

    [Fact]
    public void NeverPartsTheTwoHalvesOfOneCharacter()
    {
        Assert.Equal(new[] { "a😀", "😀😀", "😀😀" }, Segments.Of("a" + Repeat("😀", 5), 4));
    }

    [Fact]
    public void LeavesOutSegmentsThatAreOnlyWhitespaceAndSendsAnAllBlankTextWhole()
    {
        Assert.Equal(new[] { "word " }, Segments.Of("word " + new string(' ', 10), 5));
        Assert.Equal(new[] { Repeat(" \n\t ", 4) }, Segments.Of(Repeat(" \n\t ", 4), 5));
    }

    [Fact]
    public void LosesNothingButBlankSegments()
    {
        var text = Repeat("The quick brown fox. Jumps over! The lazy dog? ", 2_000);
        var segments = Segments.Of(text);
        Assert.Equal(text, string.Concat(segments));
        Assert.All(segments, segment => Assert.InRange(segment.Length, 1, DetoxifyClient.MaxTextLength));
    }
}

/// <summary>A long text through the client, against a handler that records the texts it is sent.</summary>
public sealed class LongTextTests
{
    private static readonly string Long = new StringBuilder().Insert(0, "First part. ", 900).Insert(10_800, "Second part. ", 600).ToString();

    private static Scores ScoresOf(double toxicity, double insult) => new(toxicity, 0.1, 0.1, 0.1, insult, 0.1);

    /// <summary>Answers with the given scores in turn, the last repeating.</summary>
    private sealed class Recording : HttpMessageHandler
    {
        private readonly Scores[] _answers;

        public Recording(params Scores[] answers) => _answers = answers;

        public List<string> Texts { get; } = new();

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var body = await request.Content!.ReadAsStringAsync(cancellationToken);
            Scores scores;
            lock (Texts)
            {
                Texts.Add(JsonDocument.Parse(body).RootElement.GetProperty("text").GetString()!);
                scores = _answers[Math.Min(Texts.Count, _answers.Length) - 1];
            }
            var json = string.Format(
                CultureInfo.InvariantCulture,
                "{{\"model\":\"detoxify\",\"scores\":{{\"toxicity\":{0},\"severe_toxicity\":{1},\"obscene\":{2},\"threat\":{3},\"insult\":{4},\"identity_attack\":{5}}}}}",
                scores.Toxicity, scores.SevereToxicity, scores.Obscene, scores.Threat, scores.Insult, scores.IdentityAttack);
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(json, Encoding.UTF8, "application/json") };
        }
    }

    private static Recording TwoAnswers() => new(ScoresOf(0.9, 0.2), ScoresOf(0.3, 0.7));

    private static DetoxifyClient Client(Recording handler, bool splitLongTexts = true) =>
        new(new HttpClient(handler), new DetoxifyOptions { ApiKey = null, SplitLongTexts = splitLongTexts });

    private static ServiceProvider Provider(Recording handler, Dictionary<string, string?> settings)
    {
        var configuration = new ConfigurationBuilder().AddInMemoryCollection(settings).Build();
        var services = new ServiceCollection();
        services.AddDetoxify(configuration.GetSection("Detoxify")).ConfigurePrimaryHttpMessageHandler(() => handler);
        return services.BuildServiceProvider();
    }

    [Fact]
    public async Task IsSentInSegmentsAndAnalyzeReturnsEachScoresHighest()
    {
        var handler = TwoAnswers();
        var result = await Client(handler).AnalyzeAsync(Long);
        Assert.Equal(2, handler.Texts.Count);
        Assert.Equal(Long, string.Concat(handler.Texts));
        Assert.Equal("detoxify", result.Model);
        Assert.Equal(ScoresOf(0.9, 0.7), result.Scores);
    }

    // Longer than one model's limit, and well within the default's.
    private static readonly string Medium = new StringBuilder().Insert(0, "Aaaa bbbb cccc. ", 200).ToString();

    /// <summary>Answers with the given bodies in turn, and records each request's text.</summary>
    private sealed class Scripted : HttpMessageHandler
    {
        private readonly string[] _answers;

        public Scripted(params string[] answers) => _answers = answers;

        public List<string> Texts { get; } = new();

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var body = await request.Content!.ReadAsStringAsync(cancellationToken);
            string answer;
            lock (Texts)
            {
                Texts.Add(JsonDocument.Parse(body).RootElement.GetProperty("text").GetString()!);
                answer = _answers[Math.Min(Texts.Count, _answers.Length) - 1];
            }
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(answer, Encoding.UTF8, "application/json") };
        }
    }

    [Fact]
    public async Task SplitsAtTheLimitOfTheModelInForceAndAtTheDefaultsForOneItDoesNotKnow()
    {
        Assert.Equal(1500, Segments.LimitOf("textdetox"));
        Assert.Equal(2000, Segments.LimitOf("unbiased"));
        Assert.Equal(DetoxifyClient.MaxTextLength, Segments.LimitOf("detoxify"));
        Assert.Equal(DetoxifyClient.MaxTextLength, Segments.LimitOf("a-later-model"));
        Assert.Equal(DetoxifyClient.MaxTextLength, Segments.LimitOf(null));

        const string One = "{\"model\":\"textdetox\",\"scores\":{\"toxicity\":0.2}}";
        var text = Medium;
        var handler = new Scripted(One);
        var client = new DetoxifyClient(new HttpClient(handler), new DetoxifyOptions { ApiKey = null, Model = "textdetox" });
        Assert.Equal(3, (await client.AnalyzeSegmentsAsync(text)).Count);
        Assert.All(handler.Texts, segment => Assert.InRange(segment.Length, 1, 1500));
        Assert.Equal(text, string.Concat(handler.Texts));
        // The call's model decides, not the client's.
        Assert.Single(await client.AnalyzeSegmentsAsync(text, new AnalyzeOptions { Model = "a-later-model" }));
    }

    [Fact]
    public async Task AnalyzeReturnsASeventhScoreFromAModelThatHasOneTheHighestAmongSegments()
    {
        static string Seven(string sexualExplicit) =>
            "{\"model\":\"unbiased\",\"scores\":{\"toxicity\":0.1,\"severe_toxicity\":0.1,\"obscene\":0.1,"
            + "\"threat\":0.1,\"insult\":0.1,\"identity_attack\":0.1,\"sexual_explicit\":" + sexualExplicit + "}}";
        var handler = new Scripted(Seven("0.2"), Seven("0.7"));
        var client = new DetoxifyClient(new HttpClient(handler), new DetoxifyOptions { ApiKey = null, Cache = null, Model = "unbiased" });
        // Longer than the model takes at once, so it is sent as two segments.
        var text = new string('a', 1_500) + " " + new string('b', 1_500);

        var result = await client.AnalyzeAsync(text);
        Assert.Equal(2, handler.Texts.Count);
        Assert.Equal(new Scores(0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.7), result.Scores);
    }

    [Fact]
    public async Task AnalyzeReturnsTheHighestOfEachScoreTheFirstSegmentHasAmongThoseThatHaveIt()
    {
        var handler = new Scripted(
            "{\"model\":\"a-later-model\",\"scores\":{\"toxicity\":0.2,\"insult\":0.5}}",
            "{\"model\":\"a-later-model\",\"scores\":{\"toxicity\":0.9,\"threat\":0.8}}",
            "{\"model\":\"a-later-model\",\"scores\":{\"toxicity\":0.1,\"insult\":0.6}}");
        var client = new DetoxifyClient(new HttpClient(handler), new DetoxifyOptions { ApiKey = null });
        var result = await client.AnalyzeAsync(Medium, new AnalyzeOptions { Model = "textdetox" });
        Assert.Equal(3, handler.Texts.Count);
        Assert.Equal("a-later-model", result.Model);
        Assert.Equal(new Scores(0.9, insult: 0.6), result.Scores);
        Assert.Null(result.Scores.Threat);
    }

    [Fact]
    public async Task GivesAnalyzeSegmentsOneResultPerSegmentAndAListOfOneForAShortText()
    {
        var client = Client(TwoAnswers());
        var results = await client.AnalyzeSegmentsAsync(Long);
        Assert.Equal(new[] { ScoresOf(0.9, 0.2), ScoresOf(0.3, 0.7) }, results.Select(result => result.Scores));
        Assert.All(results, result => Assert.Equal("detoxify", result.Model));
        Assert.Single(await client.AnalyzeSegmentsAsync("short"));
    }

    [Fact]
    public async Task CachesEachSegmentSoARepeatSendsNothingAndTheCacheKeepsItsOwnResults()
    {
        var handler = TwoAnswers();
        var client = Client(handler);
        var first = await client.AnalyzeAsync(Long);
        var again = await client.AnalyzeAsync(Long);
        // Results cannot be changed, so what matters is that the highest scores went into a new one.
        Assert.NotSame(first, again);
        Assert.Equal(ScoresOf(0.9, 0.7), again.Scores);
        Assert.Equal(ScoresOf(0.9, 0.2), (await client.AnalyzeSegmentsAsync(Long))[0].Scores);
        Assert.Equal(2, handler.Texts.Count);
    }

    [Fact]
    public async Task StopsAtTheFirstError()
    {
        var handler = new Recording(ScoresOf(double.NaN, 0.1));
        // NaN is not JSON, so the first answer is unreadable: an error that is not retried.
        await Assert.ThrowsAsync<DetoxifyException>(() => Client(handler).AnalyzeSegmentsAsync(Long));
        Assert.Single(handler.Texts);
    }

    [Fact]
    public async Task IsSentWholeWithSplitLongTextsOff()
    {
        var handler = new Recording(ScoresOf(0.1, 0.1));
        Assert.Single(await Client(handler, splitLongTexts: false).AnalyzeSegmentsAsync(Long));
        Assert.Equal(new[] { Long }, handler.Texts);
    }

    [Fact]
    public async Task ClientsFromAddDetoxifySplitAndShareTheSegmentsCache()
    {
        var handler = TwoAnswers();
        using var provider = Provider(handler, new Dictionary<string, string?> { ["Detoxify:ApiKey"] = "" });
        var result = await provider.GetRequiredService<DetoxifyClient>().AnalyzeAsync(Long);
        var results = await provider.GetRequiredService<IDetoxifyClient>().AnalyzeSegmentsAsync(Long);
        Assert.Equal(ScoresOf(0.9, 0.7), result.Scores);
        Assert.Equal(2, results.Count);
        Assert.Equal(2, handler.Texts.Count);
    }

    [Fact]
    public async Task AddDetoxifyTakesSplitLongTextsFromConfigurationOrAnAction()
    {
        var bound = new Recording(ScoresOf(0.1, 0.1));
        using var provider = Provider(bound, new Dictionary<string, string?>
        {
            ["Detoxify:ApiKey"] = "",
            ["Detoxify:SplitLongTexts"] = "false",
        });
        await provider.GetRequiredService<IDetoxifyClient>().AnalyzeAsync(Long);
        Assert.Equal(new[] { Long }, bound.Texts);

        var configured = new Recording(ScoresOf(0.1, 0.1));
        var services = new ServiceCollection();
        services.AddDetoxify(options =>
        {
            options.ApiKey = null;
            options.SplitLongTexts = false;
        }).ConfigurePrimaryHttpMessageHandler(() => configured);
        using var second = services.BuildServiceProvider();
        await second.GetRequiredService<DetoxifyClient>().AnalyzeAsync(Long);
        Assert.Equal(new[] { Long }, configured.Texts);
    }
}
