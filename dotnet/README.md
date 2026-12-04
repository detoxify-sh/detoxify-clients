# DetoxifySh

The .NET client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from one
call. For ASP.NET Core and any other .NET app: .NET 10 and, through .NET Standard 2.0, every older
.NET and .NET Framework 4.6.2 and later.

```sh
dotnet add package DetoxifySh
```

## ASP.NET Core

Register it once; it then comes from dependency injection, pooled by `IHttpClientFactory`:

```csharp
builder.Services.AddDetoxify(builder.Configuration.GetSection("Detoxify"));

app.MapPost("/comments", async (Comment comment, IDetoxifyClient detoxify) =>
{
    var result = await detoxify.AnalyzeAsync(comment.Text);
    return result.Scores.Toxicity > 0.8 ? Results.Accepted() : Results.Ok();
});
```

```json
{ "Detoxify": { "ApiKey": "dtx_…" } }
```

Or `services.AddDetoxify(options => options.ApiKey = "dtx_…")`. Inject `IDetoxifyClient` to mock it in
your own tests. `samples/AspNetCoreSample` is a complete app.

## Anywhere else

```csharp
using DetoxifySh;

using var detoxify = new DetoxifyClient(); // reads DETOXIFY_API_KEY
var result = await detoxify.AnalyzeAsync("You are a wonderful person");
```

Keep one client for the life of the app rather than one per call.

`result.Scores` has six probabilities from 0 to 1: `Toxicity`, `SevereToxicity`, `Obscene`,
`Threat`, `Insult` and `IdentityAttack`. Your application chooses the thresholds.

## Configuration

`DetoxifyOptions`, or the same names in configuration:

- `ApiKey`: starts as `DETOXIFY_API_KEY`; null calls without a key.
- `BaseUrl`: defaults to `https://api.detoxify.sh`.
- `Timeout`: per attempt, default 30 seconds (`"00:00:30"` in configuration).
- `MaxRetries`: default 2.
- `Cache`: `MaxSize`, default 1000, and `MaxAge`, default six hours (`"06:00:00"`). Null, or a
  `MaxSize` of 0, turns it off.
- `SplitLongTexts`: default true; see Long texts.

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. `AnalyzeAsync` takes a `CancellationToken`, which also
cancels any wait before a retry.

## Long texts

The API takes up to 20,000 characters in one request (`DetoxifyClient.MaxTextLength`, counted as
.NET counts a string's `Length`). A longer text is sent as several requests, one after another,
each cut after a sentence where one ends in reach, otherwise after a word.

- `AnalyzeAsync(text)` returns one result: for each score, the highest among the segments. A text
  is as toxic as its worst part.
- `AnalyzeSegmentsAsync(text)` returns a list with one result for each segment, in order. It is
  always a list, of one result for a text that fits in one request.

```csharp
var results = await detoxify.AnalyzeSegmentsAsync(longText);

foreach (var result in results) Console.WriteLine(result.Scores.Toxicity);
```

Each segment is a request of its own: it is charged, retried and cached as one. If a segment
fails, its error is thrown and the rest are not sent. With `SplitLongTexts` false a long text is
sent whole and the API refuses it with an `InvalidRequestException`.

## Errors

Everything the client throws is a `DetoxifyException`, with:

- `Code`: the API's stable error code;
- `Status`: the HTTP status;
- `Message`: for people, and it may change;
- `Details`: per-field problems, on `invalid_request`;
- `HelpUrl`: where to subscribe, pay or sign up;
- `RetryAfter`: seconds, if the API said.

Catch a subclass to handle one kind of problem:

| Class                         | When                                                                    |
| ----------------------------- | ----------------------------------------------------------------------- |
| `InvalidRequestException`     | The text is empty or too long (`invalid_request`, `payload_too_large`). |
| `AuthenticationException`     | The API key was not accepted.                                           |
| `QuotaExceededException`      | The free plan's month, or the anonymous day, is used up. See `HelpUrl`. |
| `AccountSuspendedException`   | Unpaid usage must be paid first. See `HelpUrl`.                         |
| `RateLimitException`          | Too many requests in a short time.                                      |
| `ServiceUnavailableException` | The service could not answer right now.                                 |
| `NetworkException`            | The API could not be reached, or did not answer in time.                |

## Retries

These are retried up to `MaxRetries` times:

- rate limits;
- a busy or briefly unavailable service;
- a failed or timed-out analysis;
- network failures.

The client waits as long as the API asks, up to 60 seconds, or else backs off exponentially from
half a second. Quota, suspension, key and validation errors are not retried.

A call the API served, but whose answer was lost on the way back, is charged again when it is
retried.

## Caching

The client remembers recent results in memory, so analyzing the same text again returns at once,
without calling the API or being charged. It keeps up to `MaxSize` results (the least recently
used go first), each for `MaxAge` after it was fetched, however often it is read. A null `MaxAge`
keeps results until they are pushed out. Errors are never kept.

```csharp
services.AddDetoxify(options => options.Cache = new DetoxifyCacheOptions
{
    MaxSize = 10_000,
    MaxAge = TimeSpan.FromDays(1),
});
```

With `AddDetoxify`, every client the container makes shares one cache, a singleton
`DetoxifyResultCache`. A client made with `new` has its own, so keep that client for the life of
the app. The cache is safe to share between threads. A request's text can be up to 20,000 characters, so
at the default size the cache holds a few tens of megabytes at most.
