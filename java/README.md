# detoxify-client

The Java client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from one
call. Java 11 and later, and Android 8.0 (API 26) and later; blocking and `CompletableFuture`; no
dependencies.

Maven:

```xml
<dependency>
  <groupId>sh.detoxify</groupId>
  <artifactId>detoxify-client</artifactId>
  <version>2.1.0</version>
</dependency>
```

Gradle: `implementation("sh.detoxify:detoxify-client:2.1.0")`.

```java
import sh.detoxify.client.AnalyzeResult;
import sh.detoxify.client.Detoxify;

Detoxify detoxify = Detoxify.create(); // reads DETOXIFY_API_KEY
AnalyzeResult result = detoxify.analyze("You are a wonderful person");

if (result.getScores().getToxicity() > 0.8) {
  // hold the comment for review
}
```

`getScores()` has six probabilities from 0 to 1: `getToxicity()`, `getSevereToxicity()`,
`getObscene()`, `getThreat()`, `getInsult()` and `getIdentityAttack()`. Your application chooses the
thresholds. `getToxicity()` is a `double`; the other five are a `Double`, null from a model that
does not return them (see [Models](#models)).

Without blocking: `detoxify.analyzeAsync(text)` returns a `CompletableFuture<AnalyzeResult>`.

To hand a text over and be sent its scores later, see
[Asynchronous calls and webhooks](#asynchronous-calls-and-webhooks).

## Configuration

```java
Detoxify detoxify = Detoxify.builder()
    .apiKey("dtx_…") // default: DETOXIFY_API_KEY; null calls without a key
    .baseUrl("https://api.detoxify.sh") // the default
    .timeout(Duration.ofSeconds(30)) // per attempt
    .maxRetries(2)
    .model("textdetox") // default: none, the API's default model; see Models
    .httpClient(myHttpClient) // optional: a java.net.http.HttpClient of your own (not on Android)
    .cache(CacheOptions.of(1000, Duration.ofHours(6))) // the default; CacheOptions.disabled() turns it off
    // or .cacheStore(store): results in Redis or a database; see A shared cache
    .splitLongTexts(true) // the default; see Long texts
    .build();
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. Keep the key on your server. In an app that runs on
someone else's device, use a publishable key instead: see the next section. A client is
thread-safe: make one and share it.

## In an app

Your API key must never be in an app you hand to other people (a desktop app, a mobile app, a
page), where anyone can read it out. Your server mints a short-lived **publishable key** with it,
and the app calls the API directly with that. What the publishable key uses counts against your
account exactly as your own calls do.

On your server:

```java
Detoxify detoxify = Detoxify.create(); // reads DETOXIFY_API_KEY

// In a route only your signed-in users can reach:
PublishableKey minted = detoxify.createPublishableKey(
    PublishableKeyOptions.builder()
        .expiresIn(Duration.ofMinutes(10)) // default an hour, at most a day
        .allowedOrigins("https://app.example.com") // only pages of yours may use it
        .maxUnits(200) // the most it may use
        .label(session.getId()) // shown beside its usage in the console; no personal data
        .build());

return minted.getKey(); // dtxp_…: send this to the app
```

Every option is optional, and `createPublishableKey()` takes the API's defaults. The result also
has `getId()`, `getExpiresAt()` (the API's ISO 8601 string), `getAllowedOrigins()`,
`getDeviceKey()`, `getMaxUnits()` and `getLabel()`, each null where the key has no such lock.
`createPublishableKeyAsync(options)` returns a `CompletableFuture<PublishableKey>`.

In the app:

```java
Detoxify detoxify = Detoxify.builder()
    // Called with this device's key; it may block. Your server mints a key locked to it:
    // PublishableKeyOptions.builder().deviceKey(thumbprintFromTheRequest)
    .publishableKey(device -> myServer.fetchDetoxifyKey(device.thumbprint()))
    .build();

AnalyzeResult result = detoxify.analyze(comment);
```

The same in Kotlin:

```kotlin
val detoxify = Detoxify.builder()
    .publishableKey { device: DeviceKey -> myServer.fetchDetoxifyKey(device.thumbprint()) }
    .build()

val scores = detoxify.analyze(comment).scores
```

That is all an app needs. The client makes a device key, hands it to your function, and signs
every request with it, so a copy of the publishable key is useless on any other device.

Given a function, the client fetches a key when it first needs one and again when the API says
the key has expired, then repeats the request. Calls made at the same time share one fetch. The
function runs on a background thread, and what it throws is what the call throws. Given a
string (`.publishableKey("dtxp_…")`), an expired key is an `AuthenticationException`
(`publishable_key_expired`).

You do not have to ask for client mode. A client given a publishable key or a device key is in
it, and **on Android every client is**, whatever it is given. Anywhere else the default is server
mode. `.mode(Mode.SERVER)` or `.mode(Mode.CLIENT)` says otherwise.

In client mode the client protects you from the mistake that matters. It never reads
`DETOXIFY_API_KEY`, it refuses an API key wherever one is given to it (a `DetoxifyException` with
the code `invalid_configuration`, before anything is sent), and it cannot mint. In server mode it
refuses a publishable key the same way.

On Android, call `analyze` off the main thread, or use `analyzeAsync`, which never uses the
network on the thread that calls it. The app needs the `INTERNET` permission. If it is shrunk
with R8, the rules it needs come with the library.

What each lock does:

- `expiresIn` always applies. Keep it short and let the client fetch a new key.
- `allowedOrigins` stops other websites using the key: browsers say which page is calling and a
  page cannot change that. A program can claim any origin, so it does not stop a determined
  copier, and an app that is not a web page sends no origin at all: lock its keys to a device
  instead.
- `maxUnits` caps what one key can use.
- `deviceKey` locks the key to one device, and does stop a copier. Giving `publishableKey` a
  function that takes the device key, as above, is all it needs.

The device key the client makes lives in memory, so each launch of the app has a new one. To keep
one, hold a P-256 key pair in a key store and give it to the client. On Android, in the Keystore:

```kotlin
val pair = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").run {
    initialize(
        KeyGenParameterSpec.Builder("detoxify-device", KeyProperties.PURPOSE_SIGN)
            .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
            .setDigests(KeyProperties.DIGEST_SHA256)
            .build()
    )
    generateKeyPair()
}

val detoxify = Detoxify.builder()
    .deviceKey(DeviceKey.of(pair))
    .publishableKey { device: DeviceKey -> myServer.fetchDetoxifyKey(device.thumbprint()) }
    .build()
```

Elsewhere, from any `java.security.KeyStore`:

```java
DeviceKey device = DeviceKey.of(
    (PrivateKey) keyStore.getKey("detoxify-device", password),
    (ECPublicKey) keyStore.getCertificate("detoxify-device").getPublicKey());
```

A device key is an EC P-256 key pair. Each request is signed with its private key (a `DPoP`
header), so a copy of the publishable key is useless anywhere else. `DeviceKey.of` only ever asks
the private key to sign (`SHA256withECDSA`), so a key that cannot be exported from its key store
works. A function that takes no device key (`.publishableKey(() -> …)`) or a string
(`.publishableKey("dtxp_…")`) sends no proof unless you also give `.deviceKey(…)`.

A publishable key cannot be revoked alone. Deleting the API key that minted them stops all of
them within five minutes. The console's Usage page lists each publishable key, what it used and
how often it was refused.

## Models

The API has more than one model. Name one for every call of a client, or for one call, which wins
over the client's:

```java
Detoxify detoxify = Detoxify.builder().model("textdetox").build();

AnalyzeResult result = detoxify.analyze("Ты замечательный человек");
AnalyzeResult other = detoxify.analyze(text, AnalyzeOptions.model("original"));

double toxicity = result.getScores().getToxicity(); // every model has it
Double insult = result.getScores().getInsult(); // null: textdetox does not return it
```

`analyzeAsync`, `analyzeSegments` and `analyzeSegmentsAsync` take the same second argument.

- With no model named, the API uses its default, `original`: English, all six scores.
- `textdetox` reads many languages and returns only `toxicity`; the other five scores are null.
- `textdetox` needs a paid plan. Without one a call is refused with a
  `PermissionDeniedException` whose code is `model_not_allowed`; `getHelpUrl()` says where to
  subscribe. It also costs more units than the default model.
- Its longest text is 1,500 characters, and the client splits a longer one (see Long texts).
  `Detoxify.MAX_TEXT_LENGTHS` has each model's limit.
- `unbiased` is English, like the default, and fairer to text that names an identity (a
  religion, a race, a sexuality). It returns the six scores and a seventh,
  `getScores().getSexualExplicit()`, which no other model has and which is null from them. It
  needs no paid plan and costs the same units, and its longest text is 2,000 characters.

`multilingual` returns the same seven scores for text in English, French, Spanish, Italian,
Portuguese, Turkish or Russian. It needs no paid plan and costs the same units, and takes up
to 12,000 characters in one request.

`granite` is English and returns one score, `toxicity`, like `textdetox`. It is a small model
and the quickest to answer. It needs no paid plan and costs the same units, and takes up to
12,000 characters in one request.

A name the client does not know is sent as given. Results are cached per model.

## Long texts

The API takes up to 12,000 characters in one request (`Detoxify.MAX_TEXT_LENGTH`, counted as
`String.length()` counts them), or as many as the model named takes. A longer text is sent as several requests, one after another, each
cut after a sentence where one ends in reach, otherwise after a word.

- `analyze(text)` returns one result: for each score the model has, the highest among the segments. A text is as
  toxic as its worst part.
- `analyzeSegments(text)` returns a list with one result for each segment, in order. It is always a
  list, of one result for a text that fits in one request.

```java
List<AnalyzeResult> results = detoxify.analyzeSegments(longText);

for (AnalyzeResult result : results) {
  System.out.println(result.getScores().getToxicity());
}
```

Without blocking: `analyzeSegmentsAsync(text)` returns a `CompletableFuture<List<AnalyzeResult>>`.

Each segment is a request of its own: it is charged, retried and cached as one. If a segment
fails, its error is thrown and the rest are not sent. With `.splitLongTexts(false)` a long text is
sent whole and the API refuses it with an `InvalidRequestException`.

## Asynchronous calls and webhooks

`analyze` waits for the scores. `submit` does not: it hands the text over and returns at once
with the id its result will have. When the text has been scored, every webhook you gave that
environment in the console is sent the result. Asynchronous calls need a paid plan and your API
key (server mode), and cost what the same `analyze` costs, once scored.

```java
Submission submission = detoxify.submit("You are a wonderful person", "production");
String id = submission.getId();
```

The second argument is one of your account's environments; a third can name a model
(`AnalyzeOptions.model("unbiased")`). Nothing is read from or kept in the cache. `submit` sends
the text whole, so one longer than the model takes is refused by the API. For those,
`submitLarge` cuts the text as `analyze` does and returns a `List<Submission>`, one submission
for each segment, each with its own id and its own delivery. If a segment is refused its error
is thrown and the rest are not sent; the ones already taken stay taken.

Without blocking: `submitAsync` and `submitLargeAsync` return a `CompletableFuture`, as do
`getResultAsync` and `waitForResultAsync` below.

### Fetching a result

```java
AsyncResult result = detoxify.getResult(id);

if (result.getStatus() == AsyncResult.Status.COMPLETED) {
  System.out.println(result.getResult().getScores().getToxicity());
} else if (result.getStatus() == AsyncResult.Status.FAILED) {
  System.out.println(result.getError().getCode());
}
// Otherwise it is PENDING: not scored yet.
```

A result is kept for three days after your last call for it. After that, or for an id that is
not yours, `getResult` throws a `DetoxifyException` whose code is `not_found`. Fetching is free.

With no webhook to receive it (a script, a test), wait for it:

```java
AsyncResult result = detoxify.waitForResult(id, Duration.ofSeconds(30));
```

It asks at once, then after half a second, doubling to five seconds between asks, and returns
the result once it is `COMPLETED` or `FAILED`. If the waits would pass the time you give (60
seconds unless you say) it throws a `DetoxifyException` whose code is `wait_timeout`; the result
may still come. Cancelling the future `waitForResultAsync` returns stops the asking.

### Receiving a webhook

Each delivery is signed with the webhook's secret (`whsec_…`, shown once in the console when
you add the webhook). `Webhooks.verify` checks the signature and the delivery's age, and returns
what it says. Give it the body exactly as it arrived, before any JSON parsing. In Spring:

```java
import sh.detoxify.client.DetoxifyException;
import sh.detoxify.client.WebhookEvent;
import sh.detoxify.client.Webhooks;

@PostMapping("/webhooks/detoxify")
ResponseEntity<Void> detoxifyWebhook(
    @RequestHeader Map<String, String> headers, @RequestBody byte[] body) {
  WebhookEvent event;

  try {
    event = Webhooks.verify(System.getenv("DETOXIFY_WEBHOOK_SECRET"), headers, body);
  } catch (DetoxifyException e) {
    if ("invalid_webhook".equals(e.getCode())) return ResponseEntity.badRequest().build();
    throw e;
  }

  // Answer within 10 seconds; do the work afterwards.
  executor.execute(
      () -> {
        if ("analysis.completed".equals(event.getType())) {
          System.out.println(event.getResultId() + " " + event.getResult().getScores().getToxicity());
        } else if ("analysis.failed".equals(event.getType())) {
          System.out.println(event.getResultId() + " " + event.getError().getCode());
        }
      });
  return ResponseEntity.noContent().build();
}
```

The headers are a `Map` from each name, in any case, to a string or to a list of strings, so
`HttpExchange.getRequestHeaders()` and `HttpHeaders.map()` can be passed as they are. The body
is a `byte[]` or a `String`. A fourth and a fifth argument set how old a delivery may be (five
minutes unless you say) and what the time is, for tests.

`event.getId()` is the same on every retry of a delivery, so drop one you have already handled.
`event.getResultId()` is the id `submit` answered with. It never carries the text. To find the
text without keeping the ids you were given, compute the id from the text:

```java
String id = Webhooks.resultId(text); // or Webhooks.resultId(text, "unbiased")
```

`Webhooks.resultId` and `Webhooks.verify` are static, and need no client and no key.

## Errors

Everything the client throws is an unchecked `DetoxifyException` (from `analyzeAsync`, the
future fails with one). It has:

- `getCode()`: the API's stable error code (`invalid_configuration` for a client set up in a way
  it refuses, found before anything is sent; `invalid_webhook` from `Webhooks.verify`;
  `wait_timeout` from `waitForResult`);
- `getStatus()`: the HTTP status;
- `getMessage()`: for people, and it may change;
- `getDetails()`: per-field problems, on `invalid_request`;
- `getHelpUrl()`: where to subscribe, pay or sign up;
- `getRetryAfter()`: seconds, if the API said.

Catch a subclass to handle one kind of problem:

| Class                         | When                                                                                                                                   |
| ----------------------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| `InvalidRequestException`     | The text is empty or too long (`invalid_request`, `payload_too_large`).                                                                |
| `AuthenticationException`     | The key was not accepted, or a publishable key has expired.                                                                            |
| `PermissionDeniedException`   | A publishable key off its origin or device, or a model or an asynchronous call your plan lacks (`model_not_allowed`, `plan_required`). |
| `QuotaExceededException`      | The month, the anonymous day or a publishable key's units are used up.                                                                 |
| `AccountSuspendedException`   | Unpaid usage must be paid first. See `getHelpUrl()`.                                                                                   |
| `RateLimitException`          | Too many requests in a short time.                                                                                                     |
| `ServiceUnavailableException` | The service could not answer right now.                                                                                                |
| `NetworkException`            | The API could not be reached, or did not answer in time.                                                                               |

```java
try {
  detoxify.analyze(text);
} catch (QuotaExceededException e) {
  System.out.println("More at " + e.getHelpUrl());
}
```

## Retries

These are retried up to `maxRetries` times:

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
without calling the API or being charged. It keeps up to `maxSize` results (the least recently
used go first), each for `maxAge` after it was fetched, however often it is read. A null `maxAge`
keeps results until they are pushed out. Errors are never kept.

The cache belongs to the client and is safe to share between threads, so keep one client and
reuse it. A request's text can be up to 12,000 characters, so at the default size the cache holds
a few tens of megabytes at most. Turn it off with `CacheOptions.disabled()` (or `null`, or a `maxSize` of 0).

### A shared cache: Redis, PostgreSQL, MariaDB and others

Memory is per process. To share results between processes or servers, give the client a store
with `.cacheStore(...)`. The client then keeps results there, in place of memory. You pass a
connection you already have; this library depends on no driver.

```java
import redis.clients.jedis.JedisPooled;
import sh.detoxify.client.Detoxify;
import sh.detoxify.client.RedisCacheStore;

JedisPooled jedis = new JedisPooled(System.getenv("REDIS_URL"));
Detoxify detoxify = Detoxify.builder()
    .cacheStore(RedisCacheStore.of(jedis::get, jedis::setex))
    .build();
```

`RedisCacheStore.of` takes two functions, Redis's GET and SETEX, from any client. That is
Jedis above (`JedisPooled` or `JedisCluster`). With Lettuce:

```java
RedisCommands<String, String> redis = RedisClient.create(redisUrl).connect().sync();
CacheStore store = RedisCacheStore.of(redis::get, redis::setex);
```

It works with Redis, Valkey, KeyDB and Dragonfly. The functions are called from several
threads at once, so give it a client that allows that: both of these do; a single `Jedis`
connection does not.

```java
import sh.detoxify.client.SqlCacheStore;
import sh.detoxify.client.SqlDialect;

// or SqlDialect.MYSQL (MariaDB too), SqlDialect.SQLITE
SqlCacheStore cache = SqlCacheStore.of(dataSource, SqlDialect.POSTGRES);

cache.createTable(); // once; or put cache.createTableSql() in a migration
Detoxify detoxify = Detoxify.builder().cacheStore(cache).build();
```

`SqlCacheStore.of` takes a `javax.sql.DataSource`: your connection pool, with your JDBC driver.
It uses one table, `detoxify_cache` (`.withTable("name")` names another), and never creates it
unasked. Rows past their time are never read; call `cache.purgeExpired()` from a scheduled job
to delete them.

What a store holds:

- **The key is a hash, never the text**: `detoxify:v4:` and the SHA-256 of the API's address,
  the model and the text. A call that names no model and one that names `original` share a
  key. The value is the scores as JSON.
- **Every Detoxify client uses the same keys and values**, so services in different languages
  share one store.
- **A result is kept six hours** from when it was fetched. `.withTtl(Duration)` on either store
  changes that.

A store never fails a call. If a read fails, or takes longer than `cacheTimeout` (default 250
milliseconds), the client calls the API; if a write does, the result is not kept. Pass
`onCacheError` to hear of it:

```java
Detoxify detoxify = Detoxify.builder()
    .cacheStore(RedisCacheStore.of(jedis::get, jedis::setex))
    .cacheTimeout(Duration.ofMillis(100))
    .onCacheError((error, operation) -> log.warn("detoxify cache {}", operation, error))
    .build();
```

`operation` is `CacheOperation.GET` or `CacheOperation.SET`. A store blocks, so the client
calls it on background threads of its own, never on the thread that called `analyze` or
`analyzeAsync`. A call over the limit is given up on and its thread interrupted, but JDBC and
Redis drivers mostly do not heed that: set your driver's or pool's own timeouts too, so a dead
connection is let go. At most 64 store calls run at once, counting those given up on that have
not returned; one more is a miss.

Anything else is two methods:

```java
CacheStore store = new CacheStore() {
  @Override
  public String get(String key) {
    return (String) memcached.get(key); // a string, or null
  }

  @Override
  public void set(String key, String value, long ttlSeconds) {
    memcached.set(key, (int) ttlSeconds, value);
  }
};
```

Both may throw anything. On Android, `.cacheStore(...)` works the same; `SqlCacheStore` needs
a `DataSource`, which an app rarely has, so there a store is usually one of your own.
