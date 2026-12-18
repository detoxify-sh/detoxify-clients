// Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.
// DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client.
using System.Text.Json;
using DetoxifySh;

var options = new DetoxifyOptions();
var baseUrl = Environment.GetEnvironmentVariable("DETOXIFY_BASE_URL");
if (!string.IsNullOrEmpty(baseUrl)) options.BaseUrl = baseUrl;

using var detoxify = new DetoxifyClient(options);

try
{
    var result = await detoxify.AnalyzeAsync(Environment.GetEnvironmentVariable("DETOXIFY_TEXT") ?? "hello");
    var s = result.Scores;
    // A model may return only toxicity: the scores it does not return are null, and left out here.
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
    Console.WriteLine(JsonSerializer.Serialize(new
    {
        ok = true,
        model = result.Model,
        scores,
    }));
}
catch (DetoxifyException e)
{
    Console.WriteLine(JsonSerializer.Serialize(new { ok = false, @class = e.GetType().Name, code = e.Code, status = e.Status }));
}
