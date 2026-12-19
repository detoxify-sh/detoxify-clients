using System.Globalization;
using System.Text;
using System.Text.Json;
using Microsoft.Extensions.Primitives;
using Xunit;

namespace DetoxifySh.Tests;

/// <summary>
/// What needs no request, against conformance/webhooks.json: the id a text's result has, and
/// checking a webhook's delivery. The file's <c>$comment</c> is the specification.
/// </summary>
public sealed class WebhookTests
{
    private static readonly JsonElement Vectors = JsonDocument.Parse(File.ReadAllText(Path.Combine(ConformanceServer.Directory, "webhooks.json"))).RootElement;

    private static IEnumerable<object[]> Named(string list) =>
        Vectors.GetProperty(list).EnumerateArray().Select(vector => new object[] { vector.GetProperty("name").GetString()! });

    private static JsonElement Vector(string list, string name) =>
        Vectors.GetProperty(list).EnumerateArray().First(vector => vector.GetProperty("name").GetString() == name);

    public static IEnumerable<object[]> ResultIds() => Named("resultIds");

    public static IEnumerable<object[]> Verifications() => Named("verifications");

    private static Dictionary<string, string> HeadersOf(JsonElement vector) =>
        vector.GetProperty("headers").EnumerateObject().ToDictionary(header => header.Name, header => header.Value.GetString()!);

    private static TimeSpan? ToleranceOf(JsonElement vector) =>
        vector.TryGetProperty("toleranceSeconds", out var seconds) ? TimeSpan.FromSeconds(seconds.GetDouble()) : null;

    private static DateTimeOffset NowOf(JsonElement vector) => DateTimeOffset.FromUnixTimeSeconds(vector.GetProperty("now").GetInt64());

    private static void AssertEvent(JsonElement want, WebhookEvent got)
    {
        Assert.Equal(want.GetProperty("id").GetString(), got.Id);
        Assert.Equal(want.GetProperty("type").GetString(), got.Type);
        Assert.Equal(want.GetProperty("created").GetString(), got.Created);
        Assert.Equal(want.GetProperty("environment").GetString(), got.Environment);
        Assert.Equal(want.GetProperty("resultId").GetString(), got.ResultId);
        // What the event does not list must be absent: null.
        if (want.TryGetProperty("result", out var result))
        {
            Assert.Equal(result.GetProperty("model").GetString(), got.Result!.Model);
            var scores = result.GetProperty("scores");
            double? Score(string name) => scores.TryGetProperty(name, out var score) ? score.GetDouble() : null;
            Assert.Equal(
                new Scores(scores.GetProperty("toxicity").GetDouble(), Score("severe_toxicity"), Score("obscene"), Score("threat"), Score("insult"), Score("identity_attack"), Score("sexual_explicit")),
                got.Result.Scores);
        }
        else
        {
            Assert.Null(got.Result);
        }
        if (want.TryGetProperty("error", out var error))
        {
            Assert.Equal(error.GetProperty("code").GetString(), got.Error!.Code);
            Assert.Equal(error.GetProperty("message").GetString(), got.Error.Message);
        }
        else
        {
            Assert.Null(got.Error);
        }
    }

    private static DetoxifyException AssertInvalid(string secret, Func<WebhookEvent> verify)
    {
        var error = Assert.Throws<DetoxifyException>(verify);
        Assert.Equal("invalid_webhook", error.Code);
        Assert.Null(error.Status);
        Assert.DoesNotContain(secret, error.ToString());
        return error;
    }

    [Fact]
    public void TheVectorsAreAllThere()
    {
        Assert.Equal(25, Vectors.GetProperty("whitespace").GetArrayLength());
        Assert.NotEmpty(ResultIds());
        Assert.NotEmpty(Vectors.GetProperty("signatures").EnumerateArray());
        Assert.NotEmpty(Verifications());
    }

    [Theory]
    [MemberData(nameof(ResultIds))]
    public void ComputesAResultsId(string name)
    {
        var vector = Vector("resultIds", name);
        var text = vector.GetProperty("text").GetString()!;
        var model = vector.GetProperty("model").GetString();
        var id = vector.GetProperty("id").GetString();
        Assert.Equal(id, DetoxifyWebhooks.ResultId(text, model));
        if (model is null) Assert.Equal(id, DetoxifyWebhooks.ResultId(text));
    }

    [Fact]
    public void EveryWhitespaceCharacterIsCleanedAwayAndNoOther()
    {
        var bare = DetoxifyWebhooks.ResultId("a b");
        foreach (var point in Vectors.GetProperty("whitespace").EnumerateArray().Select(point => (char)point.GetInt32()))
        {
            Assert.Equal(bare, DetoxifyWebhooks.ResultId($"{point}a{point}{point}b{point}"));
        }
        // Whitespace to .NET (char.IsWhiteSpace, Trim) or to others, and not to the API.
        foreach (var point in new[] { '\u0085', '\u001C', '\u001F', '᠎', '​' })
        {
            Assert.NotEqual(bare, DetoxifyWebhooks.ResultId($"{point}a b"));
        }
    }

    [Fact]
    public void RefusesNoText()
    {
        Assert.Throws<ArgumentNullException>(() => DetoxifyWebhooks.ResultId(null!));
    }

    [Fact]
    public void ComputesEverySignatureVector()
    {
        foreach (var vector in Vectors.GetProperty("signatures").EnumerateArray())
        {
            var stamp = vector.GetProperty("timestamp");
            var timestamp = stamp.ValueKind == JsonValueKind.Number ? stamp.GetInt64().ToString(CultureInfo.InvariantCulture) : stamp.GetString()!;
            var secret = vector.GetProperty("secret").GetString()!;
            var body = vector.GetProperty("body").GetString()!;
            var signature = vector.GetProperty("signature").GetString()!;
            var now = DateTimeOffset.FromUnixTimeSeconds(long.Parse(timestamp, CultureInfo.InvariantCulture));
            Dictionary<string, string> Headers(string signed) => new()
            {
                ["webhook-id"] = vector.GetProperty("id").GetString()!,
                ["webhook-timestamp"] = timestamp,
                ["webhook-signature"] = signed,
            };

            // The signature computed here is not shown, so it is told by what it accepts: the
            // vector's, and not the vector's with its last digit changed. A body that is then
            // not an event is refused for that, which is past the signature.
            DetoxifyException? Refusal(string signed)
            {
                try
                {
                    DetoxifyWebhooks.Verify(secret, Headers(signed), body, now: now);
                    return null;
                }
                catch (DetoxifyException error)
                {
                    return error;
                }
            }

            var genuine = Refusal(signature);
            if (genuine is not null) Assert.Contains("not an event", genuine.Message);
            var changed = Refusal(signature.Substring(0, signature.Length - 1) + (signature.EndsWith('0') ? "1" : "0"));
            Assert.Equal("invalid_webhook", changed!.Code);
            Assert.Contains("does not match", changed.Message);
        }
    }

    [Theory]
    [MemberData(nameof(Verifications))]
    public void ChecksADelivery(string name)
    {
        var vector = Vector("verifications", name);
        var secret = vector.GetProperty("secret").GetString()!;
        var body = vector.GetProperty("body").GetString()!;
        var bytes = Encoding.UTF8.GetBytes(body);
        var headers = HeadersOf(vector);
        var asAspNetHasThem = headers.ToDictionary(header => header.Key, header => new StringValues(header.Value));
        var verifications = new Func<WebhookEvent>[]
        {
            () => DetoxifyWebhooks.Verify(secret, headers, body, ToleranceOf(vector), NowOf(vector)),
            () => DetoxifyWebhooks.Verify(secret, headers, bytes, ToleranceOf(vector), NowOf(vector)),
            () => DetoxifyWebhooks.Verify(secret, asAspNetHasThem, body, ToleranceOf(vector), NowOf(vector)),
            () => DetoxifyWebhooks.Verify(secret, asAspNetHasThem, bytes, ToleranceOf(vector), NowOf(vector)),
        };

        foreach (var verify in verifications)
        {
            if (vector.GetProperty("valid").GetBoolean()) AssertEvent(vector.GetProperty("event"), verify());
            else AssertInvalid(secret, verify);
        }
    }

    [Fact]
    public void TakesTheHeadersOfAnHttpRequestMessage()
    {
        var vector = Vector("verifications", "completed");
        using var request = new HttpRequestMessage();
        using var bare = new HttpRequestMessage();
        foreach (var header in HeadersOf(vector)) request.Headers.TryAddWithoutValidation(header.Key, header.Value);
        var secret = vector.GetProperty("secret").GetString()!;
        var body = vector.GetProperty("body").GetString()!;

        AssertEvent(vector.GetProperty("event"), DetoxifyWebhooks.Verify(secret, request.Headers, body, now: NowOf(vector)));
        AssertEvent(vector.GetProperty("event"), DetoxifyWebhooks.Verify(secret, request.Headers, Encoding.UTF8.GetBytes(body), now: NowOf(vector)));
        AssertInvalid(secret, () => DetoxifyWebhooks.Verify(secret, bare.Headers, body, now: NowOf(vector)));
    }

    [Fact]
    public void ABodyOfOtherBytesIsNotTheBodyThatWasSigned()
    {
        var vector = Vector("verifications", "completed");
        var secret = vector.GetProperty("secret").GetString()!;
        // The same JSON written out again, as a framework that had parsed it would hand it over.
        var rewritten = Encoding.UTF8.GetBytes(vector.GetProperty("body").GetString()!.Replace("\":", "\": ", StringComparison.Ordinal));
        var error = AssertInvalid(secret, () => DetoxifyWebhooks.Verify(secret, HeadersOf(vector), rewritten, now: NowOf(vector)));
        Assert.Contains("does not match", error.Message);
    }

    [Fact]
    public void AnOldDeliveryIsRefusedByTheClockWhenNoTimeIsGiven()
    {
        // The vectors' deliveries were signed for one fixed moment, which is not now.
        var vector = Vector("verifications", "completed");
        var secret = vector.GetProperty("secret").GetString()!;
        var error = AssertInvalid(secret, () => DetoxifyWebhooks.Verify(secret, HeadersOf(vector), vector.GetProperty("body").GetString()!));
        Assert.Contains("too far from now", error.Message);
    }

    [Fact]
    public void ATimestampTooLongToBeATimeIsFarFromNow()
    {
        var headers = new Dictionary<string, string>
        {
            ["webhook-id"] = "dlv_1",
            ["webhook-timestamp"] = new string('9', 400),
            ["webhook-signature"] = "v1=00",
        };
        var error = AssertInvalid("whsec_test", () => DetoxifyWebhooks.Verify("whsec_test", headers, "{}"));
        Assert.Contains("too far from now", error.Message);
    }

    [Fact]
    public void NoSecretIsAMistakeInTheSetupNotABadDelivery()
    {
        var vector = Vector("verifications", "completed");
        foreach (var secret in new[] { "", null })
        {
            var error = Assert.Throws<DetoxifyException>(() => DetoxifyWebhooks.Verify(secret!, HeadersOf(vector), vector.GetProperty("body").GetString()!, now: NowOf(vector)));
            Assert.Equal("invalid_configuration", error.Code);
            Assert.Null(error.Status);
        }
    }

    [Fact]
    public void RefusesNoHeadersAndNoBody()
    {
        var headers = new Dictionary<string, string>();
        Assert.Throws<ArgumentNullException>(() => DetoxifyWebhooks.Verify("whsec_test", (Dictionary<string, string>)null!, "{}"));
        Assert.Throws<ArgumentNullException>(() => DetoxifyWebhooks.Verify("whsec_test", headers, (string)null!));
        Assert.Throws<ArgumentNullException>(() => DetoxifyWebhooks.Verify("whsec_test", headers, (byte[])null!));
    }
}
