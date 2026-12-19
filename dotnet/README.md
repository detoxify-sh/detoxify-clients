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
`Threat`, `Insult` and `IdentityAttack`. Your application chooses the thresholds. `Toxicity` is
a `double`; the other five are `double?`, because another model may not return them (see Models).

## Configuration

`DetoxifyOptions`, or the same names in configuration:

- `Mode`: `Server` or `Client`. Unset, it is `Client` when a publishable key is given and
  `Server` otherwise; see In an app.
- `ApiKey`: `DETOXIFY_API_KEY` until it is set; null calls without a key. Server mode only.
- `PublishableKey`, `PublishableKeyProvider`, `DeviceKey`: client mode only; see In an app.
- `Model`: the model for every call; null (the default) is the API's default model. See Models.
- `BaseUrl`: defaults to `https://api.detoxify.sh`.
- `Timeout`: per attempt, default 30 seconds (`"00:00:30"` in configuration).
- `MaxRetries`: default 2.
- `Cache`: `MaxSize`, default 1000, and `MaxAge`, default six hours (`"06:00:00"`). Null, or a
  `MaxSize` of 0, turns it off.
- `CacheStore`: keeps results in Redis or a database in place of memory; see A shared cache.
  `CacheTimeout` (default 250 ms) and `OnCacheError` go with it.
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

## Models

With no model named, the API scores with its default model, `detoxify`, which returns all six
scores. Name another for every call with the `Model` option, or for one call with
`AnalyzeOptions`, which wins over the client's:

```csharp
services.AddDetoxify(options => options.Model = "textdetox");

// Or for one call:
var result = await detoxify.AnalyzeAsync("Ты замечательный человек", new AnalyzeOptions { Model = "textdetox" });

if (result.Scores.Toxicity > 0.8) { /* ... */ }
var insult = result.Scores.Insult; // null: this model does not return it
```

`AnalyzeSegmentsAsync` takes the same options.

`textdetox` reads many languages and returns only `Toxicity`: the other five scores are null.
It needs a paid plan (otherwise a `PermissionDeniedException` with the code `model_not_allowed`,
and where to subscribe in `HelpUrl`) and costs more units for a request. Its longest text is 1,500
characters; the client splits longer ones (see Long texts). Results are cached for each model
separately.

`unbiased` is English, like the default, and fairer to text that names an identity (a religion,
a race, a sexuality). It returns the six scores and a seventh, `Scores.SexualExplicit`, which no
other model has and which is null from them. It needs no paid plan and costs the same units, and
its longest text is 2,000 characters.

`multilingual` returns the same seven scores for text in English, French, Spanish, Italian,
Portuguese, Turkish or Russian. It needs no paid plan and costs the same units, and takes up
to 12,000 characters in one request.

`granite` is English and returns one score, `toxicity`, like `textdetox`. It is a small model
and the quickest to answer. It needs no paid plan and costs the same units, and takes up to
12,000 characters in one request.

## Long texts

The API takes up to 12,000 characters in one request (`DetoxifyClient.MaxTextLength`, counted as
.NET counts a string's `Length`), or the model's own limit when you name one
(`DetoxifyClient.MaxTextLengths`). A longer text is sent as several requests, one after another,
each cut after a sentence where one ends in reach, otherwise after a word.

- `AnalyzeAsync(text)` returns one result: for each score the model returns, the highest among
  the segments. A text is as toxic as its worst part.
- `AnalyzeSegmentsAsync(text)` returns a list with one result for each segment, in order. It is
  always a list, of one result for a text that fits in one request.

```csharp
var results = await detoxify.AnalyzeSegmentsAsync(longText);

foreach (var result in results) Console.WriteLine(result.Scores.Toxicity);
```

Each segment is a request of its own: it is charged, retried and cached as one. If a segment
fails, its error is thrown and the rest are not sent. With `SplitLongTexts` false a long text is
sent whole and the API refuses it with an `InvalidRequestException`.

## Asynchronous calls and webhooks

`AnalyzeAsync` waits for the scores. `SubmitAsync` does not: it hands the text over and returns
at once with the id its result will have. When the text has been scored, every webhook you gave
that environment in the console is sent the result. Asynchronous calls need a paid plan and your
API key (server mode), and cost what the same `AnalyzeAsync` costs, once scored.

```csharp
var submission = await detoxify.SubmitAsync("You are a wonderful person", "production");
var id = submission.Id;
```

The environment is one of your account's environments; a model can be named too, with
`AnalyzeOptions`. Nothing is read from or kept in the cache. `SubmitAsync` sends the text whole,
so one longer than the model takes is refused by the API. For those, `SubmitLargeAsync` cuts the
text as `AnalyzeAsync` does and returns a list, one submission for each segment, each with its
own id and its own delivery. If a segment is refused its error is thrown and the rest are not
sent; the ones already taken stay taken.

### Fetching a result

```csharp
var result = await detoxify.GetResultAsync(id);

if (result.Status == AsyncResultStatus.Completed) Console.WriteLine(result.Result!.Scores.Toxicity);
else if (result.Status == AsyncResultStatus.Failed) Console.WriteLine(result.Error!.Code);
// Otherwise it is AsyncResultStatus.Pending: not scored yet.
```

A result is kept for three days after your last call for it. After that, or for an id that is
not yours, `GetResultAsync` throws a `DetoxifyException` whose `Code` is `not_found`. Fetching is
free.

With no webhook to receive it (a script, a test), wait for it:

```csharp
var result = await detoxify.WaitForResultAsync(id, TimeSpan.FromSeconds(30));
```

It asks at once, then after half a second, doubling to five seconds between asks, and returns
the result once it is completed or failed. If the waits would pass the timeout (60 seconds
unless you say) it throws a `DetoxifyException` whose `Code` is `wait_timeout`; the result may
still come.

### Receiving a webhook

Each delivery is signed with the webhook's secret (`whsec_…`, shown once in the console when
you add the webhook). `DetoxifyWebhooks.Verify` checks the signature and the delivery's age, and
returns what it says. Give it the body exactly as it arrived, before any JSON parsing:

```csharp
app.MapPost("/webhooks/detoxify", async (HttpRequest request, IConfiguration configuration) =>
{
    using var raw = new MemoryStream();
    await request.Body.CopyToAsync(raw);

    WebhookEvent delivery;
    try
    {
        delivery = DetoxifyWebhooks.Verify(configuration["Detoxify:WebhookSecret"]!, request.Headers, raw.ToArray());
    }
    catch (DetoxifyException e) when (e.Code == "invalid_webhook")
    {
        return Results.BadRequest();
    }

    // Answer within 10 seconds; do the work afterwards.
    _ = Task.Run(() =>
    {
        if (delivery.Type == "analysis.completed") Console.WriteLine($"{delivery.ResultId} {delivery.Result!.Scores.Toxicity}");
        else if (delivery.Type == "analysis.failed") Console.WriteLine($"{delivery.ResultId} {delivery.Error!.Code}");
    });

    return Results.NoContent();
});
```

`Verify` takes the headers as ASP.NET Core holds them (`Request.Headers`), as `System.Net.Http`
does, or as any pairs of name and value, and the body as bytes or as a string.

`delivery.Id` is the same on every retry of a delivery, so drop one you have already handled.
`delivery.ResultId` is the id `SubmitAsync` answered with. It never carries the text. To find the
text without keeping the ids you were given, compute the id from the text:

```csharp
var id = DetoxifyWebhooks.ResultId(text); // or DetoxifyWebhooks.ResultId(text, "unbiased")
```

`DetoxifyWebhooks.ResultId` and `DetoxifyWebhooks.Verify` need no client and no key.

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

| Class                         | When                                                                                                                                                                      |
| ----------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `InvalidRequestException`     | The text is empty or too long (`invalid_request`, `payload_too_large`).                                                                                                   |
| `AuthenticationException`     | The key was not accepted, or a publishable key has expired.                                                                                                               |
| `PermissionDeniedException`   | A publishable key used from an origin or device it is not locked to, or a model or an asynchronous call the plan does not include (`model_not_allowed`, `plan_required`). |
| `QuotaExceededException`      | The month, the anonymous day or a publishable key's units are used up.                                                                                                    |
| `AccountSuspendedException`   | Unpaid usage must be paid first. See `HelpUrl`.                                                                                                                           |
| `RateLimitException`          | Too many requests in a short time.                                                                                                                                        |
| `ServiceUnavailableException` | The service could not answer right now.                                                                                                                                   |
| `NetworkException`            | The API could not be reached, or did not answer in time.                                                                                                                  |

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
the app. The cache is safe to share between threads. A request's text can be up to 12,000 characters, so
at the default size the cache holds a few tens of megabytes at most.

## A shared cache: Redis, PostgreSQL, MariaDB and others

Memory is per process. To share results between processes or servers, set `CacheStore`. The
client then keeps results there, in place of memory. You pass a connection you already have;
this package depends on no driver.

With [StackExchange.Redis](https://www.nuget.org/packages/StackExchange.Redis):

```csharp
using DetoxifySh;
using StackExchange.Redis;

var redis = await ConnectionMultiplexer.ConnectAsync(builder.Configuration["Redis"]!);
var db = redis.GetDatabase();

builder.Services.AddDetoxify(options => options.CacheStore = new DetoxifyRedisStore(
    async key => await db.StringGetAsync(key),
    (key, value, timeToLive) => db.StringSetAsync(key, value, timeToLive)));
```

`DetoxifyRedisStore` takes the two calls, `GET` and `SET` with an expiry, so it works with any
Redis client, and with Redis, Valkey, KeyDB and Dragonfly.

With a database, through ADO.NET and the driver you already use (Npgsql, MySqlConnector,
Microsoft.Data.Sqlite):

```csharp
using DetoxifySh;
using Npgsql;

var dataSource = NpgsqlDataSource.Create(builder.Configuration.GetConnectionString("Database")!);
var cache = new DetoxifySqlStore(dataSource, DetoxifySqlDialect.Postgres); // or MySql (MariaDB too), Sqlite

await cache.CreateTableAsync(); // once; or put cache.Statements.CreateTable in a migration
builder.Services.AddDetoxify(options => options.CacheStore = cache);
```

`DetoxifySqlStore` takes a `DbDataSource` (.NET 7 and later), or a function that gives a new
connection, such as `() => new NpgsqlConnection(connectionString)`. It opens the connection for
each call and disposes it, which returns it to the driver's pool. It uses one table,
`detoxify_cache` (the `table` argument names another), and never creates it unasked. Rows past
their time are never read; call `cache.PurgeExpiredAsync()` from a scheduled job to delete them.

A client made with `new` takes the same option: `new DetoxifyClient(new DetoxifyOptions { CacheStore = cache })`.
With `AddDetoxify` you can also register the store as a service, when making it needs the
container; `CacheStore` wins if both are given:

```csharp
builder.Services.AddSingleton<IDetoxifyCacheStore>(provider =>
    new DetoxifySqlStore(provider.GetRequiredService<NpgsqlDataSource>(), DetoxifySqlDialect.Postgres));
builder.Services.AddDetoxify();
```

What a store holds:

- **The key is a hash, never the text**: `detoxify:v4:` and the SHA-256 of the API's address,
  the model and the text. A call that names no model and one that names `detoxify` share a
  key. The value is the scores as JSON.
- **Every Detoxify client uses the same keys and values**, so services in different languages
  share one store.
- **A result is kept six hours** from when it was fetched. The `timeToLive` argument of either
  store changes that. `Cache.MaxSize` and `Cache.MaxAge` are for memory only.

A store never fails a call. If a read fails, or takes longer than `CacheTimeout` (default
250 ms), the client calls the API; if a write does, the result is not kept. The limit holds
even when a driver ignores cancellation or blocks its thread. Set `OnCacheError` to hear of it:

```csharp
builder.Services.AddDetoxify(options =>
{
    options.CacheStore = cache;
    options.CacheTimeout = TimeSpan.FromMilliseconds(100);
    options.OnCacheError = (error, operation) => Console.Error.WriteLine($"detoxify cache {operation}: {error.Message}");
});
```

Anything else is two methods. This one keeps results in an `IDistributedCache`
(Microsoft.Extensions.Caching), whatever is behind it:

```csharp
using DetoxifySh;
using Microsoft.Extensions.Caching.Distributed;

public sealed class DistributedCacheStore(IDistributedCache cache) : IDetoxifyCacheStore
{
    public async ValueTask<string?> GetAsync(string key, CancellationToken cancellationToken) =>
        await cache.GetStringAsync(key, cancellationToken);

    public async ValueTask SetAsync(string key, string value, TimeSpan timeToLive, CancellationToken cancellationToken) =>
        await cache.SetStringAsync(
            key, value, new DistributedCacheEntryOptions { AbsoluteExpirationRelativeToNow = timeToLive }, cancellationToken);
}

builder.Services.AddSingleton<IDetoxifyCacheStore, DistributedCacheStore>();
builder.Services.AddDetoxify();
```
