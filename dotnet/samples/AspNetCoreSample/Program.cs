// A comment box that holds back toxic comments: the smallest ASP.NET Core app using DetoxifySh.
//
//   export Detoxify__ApiKey=dtx_…   (or put it in appsettings.json under "Detoxify")
//   dotnet run
//   curl -X POST localhost:5000/comments -H 'content-type: application/json' -d '{"text":"hello"}'
using DetoxifySh;

var builder = WebApplication.CreateBuilder(args);

builder.Services.AddDetoxify(builder.Configuration.GetSection("Detoxify"));

var app = builder.Build();

app.MapPost("/comments", async (Comment comment, IDetoxifyClient detoxify, CancellationToken cancellationToken) =>
{
    try
    {
        var result = await detoxify.AnalyzeAsync(comment.Text, cancellationToken);
        return result.Scores.Toxicity > 0.8
            ? Results.Ok(new { published = false, reason = "held for review" })
            : Results.Ok(new { published = true });
    }
    catch (QuotaExceededException e)
    {
        return Results.Problem($"Moderation is unavailable until the allowance renews: {e.HelpUrl}", statusCode: 503);
    }
});

app.Run();

internal sealed record Comment(string Text);
