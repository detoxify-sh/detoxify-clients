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

- `Mode`: `Server` or `Client`. Unset, it is `Client` when a publishable key is given and
  `Server` otherwise; see In an app.
- `ApiKey`: `DETOXIFY_API_KEY` until it is set; null calls without a key. Server mode only.
- `PublishableKey`, `PublishableKeyProvider`, `DeviceKey`: client mode only; see In an app.
- `BaseUrl`: defaults to `https://api.detoxify.sh`.
- `Timeout`: per attempt, default 30 seconds (`"00:00:30"` in configuration).
- `MaxRetries`: default 2.
- `Cache`: `MaxSize`, default 1000, and `MaxAge`, default six hours (`"06:00:00"`). Null, or a
  `MaxSize` of 0, turns it off.
- `SplitLongTexts`: default true; see Long texts.

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. Keep the key on your server. In an app on someone's device,
use a publishable key instead: see the next section. `AnalyzeAsync` takes a `CancellationToken`, which also
cancels any wait before a retry.

## In an app

Your API key must never be in an app on someone's device (.NET MAUI, a desktop app, Blazor
WebAssembly), where anyone can read it. Your server mints a short-lived **publishable key** with
it, and the app calls the API directly with that. What the publishable key uses counts against
your account exactly as your own calls do.

On your server (`Mode = DetoxifyMode.Server`, the default):

```csharp
// In a route only your signed-in users can reach:
app.MapGet("/detoxify-key", async (IDetoxifyClient detoxify, CancellationToken cancellationToken) =>
{
    var publishable = await detoxify.CreatePublishableKeyAsync(new PublishableKeyOptions
    {
        ExpiresIn = TimeSpan.FromMinutes(10), // default an hour, at most a day
        AllowedOrigins = new[] { "https://app.example.com" }, // for a web page: only yours may use it
        MaxUnits = 200, // the most it may use
        Label = "session 42", // shown beside its usage in the console; no personal data
    }, cancellationToken);

    return publishable.Key;
}).RequireAuthorization();
```

In the app:

```csharp
var detoxify = new DetoxifyClient(new DetoxifyOptions
{
    PublishableKeyProvider = cancellationToken =>
        http.GetStringAsync("https://app.example.com/detoxify-key", cancellationToken),
});

var result = await detoxify.AnalyzeAsync(comment);
```

Given a `PublishableKeyProvider`, the client fetches a key when it first needs one and again when
the API says the key has expired, then repeats the request. Calls made together share one fetch,
and what the provider throws reaches your call unchanged. Given only a `PublishableKey` string, an
expired key is an `AuthenticationException` (`publishable_key_expired`). With `AddDetoxify`, every
client the container makes shares the fetched key, a singleton `DetoxifyPublishableKeys`.

A client given a publishable key (the string, the provider, or a `DeviceKey`) is in client mode
without being told; `Mode` is there to say otherwise.

In client mode the client protects you from the mistake that matters. It never reads
`DETOXIFY_API_KEY`, it refuses an API key wherever one is given to it (a `DetoxifyException` with
code `invalid_configuration`, before anything is sent), and it cannot mint. In server mode it
refuses a publishable key the same way.

What each lock does:

- `ExpiresIn` always applies. Keep it short and let the client fetch a new key.
- `AllowedOrigins` stops other websites using the key: browsers say which page is calling and a
  page cannot change that. A program can claim any origin, so it does not stop a determined
  copier; the expiry and `MaxUnits` limit what one gets.
- `MaxUnits` caps what one key can use.
- `DeviceKey` locks the key to one device, and does stop a copier:

```csharp
var device = DeviceKey.Create();
var key = await http.GetStringAsync($"https://app.example.com/detoxify-key?device={device.Thumbprint}");
// on your server: new PublishableKeyOptions { DeviceKey = thumbprintFromTheRequest }

var detoxify = new DetoxifyClient(new DetoxifyOptions
{
    PublishableKey = key,
    DeviceKey = device,
});
```

Each request is signed with the device's private key (a `DPoP` header), so a copy of the
publishable key is useless anywhere else. `DeviceKey.Create()` keeps the private key in memory, for
as long as the app runs. To keep one device key across launches, pass `new DeviceKey(ecdsa)` an
`ECDsa` on the P-256 curve that the platform's key store holds, where the private key cannot be
read out.

A publishable key cannot be revoked alone. Deleting the API key that minted them stops all of
them within five minutes. The console's Usage page lists each publishable key, what it used and
how often it was refused.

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

- `Code`: the API's stable error code, or `invalid_configuration` for a client set up in a way it
  refuses;
- `Status`: the HTTP status;
- `Message`: for people, and it may change;
- `Details`: per-field problems, on `invalid_request`;
- `HelpUrl`: where to subscribe, pay or sign up;
- `RetryAfter`: seconds, if the API said.

Catch a subclass to handle one kind of problem:

| Class                         | When                                                                    |
| ----------------------------- | ----------------------------------------------------------------------- |
| `InvalidRequestException`     | The text is empty or too long (`invalid_request`, `payload_too_large`). |
| `AuthenticationException`     | The key was not accepted, or a publishable key has expired.             |
| `PermissionDeniedException`   | A publishable key used from an origin or device it is not locked to.    |
| `QuotaExceededException`      | The month, the anonymous day or a publishable key's units are used up.  |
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
