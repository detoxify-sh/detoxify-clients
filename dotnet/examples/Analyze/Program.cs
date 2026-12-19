// Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.
// DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client.
// With DETOXIFY_EXAMPLE_ENVIRONMENT set, the text is submitted to be scored later (which needs
// a paid plan) and the result waited for, in place of a call that waits.
using System.Text.Json;
using DetoxifySh;

var options = new DetoxifyOptions();
var baseUrl = Environment.GetEnvironmentVariable("DETOXIFY_BASE_URL");
if (!string.IsNullOrEmpty(baseUrl)) options.BaseUrl = baseUrl;

using var detoxify = new DetoxifyClient(options);
var text = Environment.GetEnvironmentVariable("DETOXIFY_TEXT") ?? "hello";
var environment = Environment.GetEnvironmentVariable("DETOXIFY_EXAMPLE_ENVIRONMENT");

// A model may return only toxicity: the scores it does not return are null, and left out here.
static Dictionary<string, double> ScoresOf(Scores s)
{
    var scores = new Dictionary<string, double> { ["toxicity"] = s.Toxicity };
    void Add(string name, double? score)
    {
        if (score is double value) scores[name] = value;
    }
    Add("severe_toxicity", s.SevereToxicity);
    Add("obscene", s.Obscene);
    Add("threat", s.Threat);
    Add("insult", s.Insult);
    Add("identity_attack", s.IdentityAttack);
    Add("sexual_explicit", s.SexualExplicit);
    return scores;
}

try
{
    if (!string.IsNullOrEmpty(environment))
    {
        var submission = await detoxify.SubmitAsync(text, environment);
        var waited = await detoxify.WaitForResultAsync(submission.Id);
        Console.WriteLine(waited.Result is { } scored
            ? JsonSerializer.Serialize(new { ok = true, id = submission.Id, model = scored.Model, scores = ScoresOf(scored.Scores) })
            : JsonSerializer.Serialize(new { ok = false, id = submission.Id, @class = nameof(DetoxifyException), code = waited.Error!.Code, status = (int?)null }));
    }
    else
    {
        var result = await detoxify.AnalyzeAsync(text);
        Console.WriteLine(JsonSerializer.Serialize(new
        {
            ok = true,
            model = result.Model,
            scores = ScoresOf(result.Scores),
        }));
    }
}
catch (DetoxifyException e)
{
    Console.WriteLine(JsonSerializer.Serialize(new { ok = false, @class = e.GetType().Name, code = e.Code, status = e.Status }));
}
