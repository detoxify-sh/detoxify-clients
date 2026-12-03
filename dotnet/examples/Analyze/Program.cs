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
    Console.WriteLine(JsonSerializer.Serialize(new
    {
        ok = true,
        model = result.Model,
        scores = new Dictionary<string, double>
        {
            ["toxicity"] = s.Toxicity,
            ["severe_toxicity"] = s.SevereToxicity,
            ["obscene"] = s.Obscene,
            ["threat"] = s.Threat,
            ["insult"] = s.Insult,
            ["identity_attack"] = s.IdentityAttack,
        },
    }));
}
catch (DetoxifyException e)
{
    Console.WriteLine(JsonSerializer.Serialize(new { ok = false, @class = e.GetType().Name, code = e.Code, status = e.Status }));
}
