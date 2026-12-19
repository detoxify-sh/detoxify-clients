# detoxify.sh/go/v2

The Go client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from one
call. It needs Go 1.25 or later and has no dependencies beyond the standard library.

```sh
go get detoxify.sh/go/v2@v2.1.2
```

```go
import detoxify "detoxify.sh/go/v2"

client := detoxify.New() // reads DETOXIFY_API_KEY
result, err := client.Analyze(ctx, "You are a wonderful person")
if err != nil {
	return err
}
if result.Scores.Toxicity > 0.8 {
	// hold the comment for review
}
```

`Scores` has six probabilities from 0 to 1: `Toxicity`, `SevereToxicity`, `Obscene`, `Threat`,
`Insult` and `IdentityAttack`. Your application chooses the thresholds. `Toxicity` is a `float64`
and always there. The other five are `*float64`: the default model returns all of them, and
another model may leave them `nil` (see Models).

## Configuration

```go
client := detoxify.New(
	detoxify.WithMode(detoxify.ModeServer),          // the default, unless given a publishable key
	detoxify.WithAPIKey("dtx_…"),                    // default: $DETOXIFY_API_KEY; "" calls without a key
	detoxify.WithModel("textdetox"),                 // default: none, the API's default model; see Models
	detoxify.WithBaseURL("https://api.detoxify.sh"), // the default
	detoxify.WithTimeout(30*time.Second),            // per attempt
	detoxify.WithMaxRetries(2),                      // 0 makes one attempt only
	detoxify.WithSplitLongTexts(true),               // the default; see Long texts
	detoxify.WithHTTPClient(http.DefaultClient),     // the default
	// The default; nil (or MaxSize: 0) turns it off.
	detoxify.WithCache(&detoxify.CacheOptions{MaxSize: 1000, MaxAge: 6 * time.Hour}),
	// Or WithCacheStore, to keep results in Redis or a database: see Caching.
)
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. Keep the key on your server. In a browser, or in an app on
someone's device, use a publishable key instead: see the next section.

A `Client` is safe for concurrent use: make one and share it. `Analyze` stops when its context is
done, including during a wait before a retry, and then returns `ctx.Err()`. To bound a whole call,
retries included, give it a context with a deadline.

## Models

With no model named, the API's default model (`detoxify`) scores the text and returns six
scores. Name another for every call of a client, or for one call, which wins over the client's:

```go
client := detoxify.New(detoxify.WithModel("textdetox"))

result, err := client.Analyze(ctx, "Ты замечательный человек")
// Or for this call only, with a client that names none:
result, err = other.Analyze(ctx, text, detoxify.Model("textdetox"))
if err != nil {
	return err
}
fmt.Println(result.Model, result.Scores.Toxicity)
if insult := result.Scores.Insult; insult != nil {
	fmt.Println(*insult) // only with a model that returns it
}
```

`AnalyzeSegments` takes `detoxify.Model` the same way. `textdetox` reads many languages and
returns only `Toxicity`: the other five scores are `nil`. It needs a paid plan, and without one
the call returns a `*PermissionDeniedError` with the code `model_not_allowed` and a `HelpURL`. A
request to it costs more units than one to the default model. Its longest text is 1,500
characters (`detoxify.MaxTextLengthOf("textdetox")`), and the client splits a longer one: see
Long texts.

`unbiased` is English, like the default, and fairer to text that names an identity (a religion,
a race, a sexuality). It returns the six scores and a seventh, `Scores.SexualExplicit`, which no
other model has and which is `nil` from them. It needs no paid plan and costs the same units, and
its longest text is 2,000 characters.

`multilingual` returns the same seven scores for text in English, French, Spanish, Italian,
Portuguese, Turkish or Russian. It needs no paid plan and costs the same units, and takes up
to 12,000 characters in one request.

`granite` is English and returns one score, `toxicity`, like `textdetox`. It is a small model
and the quickest to answer. It needs no paid plan and costs the same units, and takes up to
12,000 characters in one request.

The name is sent as given, so a model newer than this client can be named; an empty name names
none. The client's cache keeps each model's result for a text apart.

## In a browser or an app

Your API key must never be in a page or an app, where anyone can read it. Your server mints a
short-lived **publishable key** with it, and the page or app calls the API directly with that.
What the publishable key uses counts against your account exactly as your own calls do.

On your server (`detoxify.ModeServer`, the default):

```go
client := detoxify.New() // reads DETOXIFY_API_KEY

// In a route only your signed-in users can reach:
func detoxifyKey(w http.ResponseWriter, r *http.Request) {
	minted, err := client.CreatePublishableKey(r.Context(), detoxify.PublishableKeyParams{
		ExpiresIn:      10 * time.Minute,                    // default an hour, at most a day
		AllowedOrigins: []string{"https://app.example.com"}, // only pages of yours may use it
		MaxUnits:       200,                                 // the most it may use
		Label:          sessionID(r),                        // shown beside its usage; no personal data
	})
	if err != nil {
		http.Error(w, "No key right now.", http.StatusBadGateway)
		return
	}
	io.WriteString(w, minted.Key)
}
```

It returns a `*PublishableKey`: `ID`, `Key` (what you send to the page or app), `ExpiresAt` and the
locks it was given. Minting is free, and is retried like `Analyze`.

A web page then calls the API with the key, through the JavaScript client or `fetch`. A Go program
on someone's device (a desktop app, a command-line tool you hand out) uses this client with the
key:

```go
client := detoxify.New(
	detoxify.WithPublishableKeyFunc(func(ctx context.Context) (string, error) {
		// Ask your own server, as the signed-in user.
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://app.example.com/detoxify-key", nil)
		if err != nil {
			return "", err
		}
		response, err := http.DefaultClient.Do(request)
		if err != nil {
			return "", err
		}
		defer response.Body.Close()
		if response.StatusCode != http.StatusOK {
			return "", fmt.Errorf("no publishable key: %s", response.Status)
		}
		key, err := io.ReadAll(response.Body)
		return strings.TrimSpace(string(key)), err
	}),
)

result, err := client.Analyze(ctx, comment)
```

Given a function, the client fetches a key when it first needs one and again when the API says
the key has expired, then repeats the request. Calls made together share one fetch, and an error
the function returns is the call's error, unchanged. `WithPublishableKey("dtxp_…")` gives a key
you already have; alone, its expiry is an `*AuthenticationError` (`publishable_key_expired`).

A client given a publishable key (or a function that fetches one, or a device key) is in client
mode without being told; `detoxify.WithMode` is there to say otherwise.

In client mode the client protects you from the mistake that matters. It never reads
`DETOXIFY_API_KEY`, it refuses an API key wherever one is given to it, and it cannot mint. In
server mode it refuses a publishable key the same way. `New` returns no error, so a refused setup
is the error of every call on that client, before anything is sent: a `*detoxify.Error` with the
code `invalid_configuration`.

What each lock does:

- `ExpiresIn` always applies. Keep it short and let the client fetch a new key.
- `AllowedOrigins` stops other websites using the key: browsers say which page is calling and a
  page cannot change that. A program can claim any origin, so it does not stop a determined
  copier, and a key locked to origins is of no use to an app that is not a web page.
- `MaxUnits` caps what one key can use.
- `DeviceKey` locks the key to one device, and does stop a copier:

```go
// In the app: make the device's key once, and keep it where only the app can read it.
device, err := detoxify.NewDeviceKey()
if err != nil {
	return err
}

client := detoxify.New(
	detoxify.WithDeviceKey(device),
	// Send device.Thumbprint() with the request for a key. Your server passes it on:
	//   CreatePublishableKey(ctx, detoxify.PublishableKeyParams{DeviceKey: thumbprint})
	detoxify.WithPublishableKeyFunc(fetchKeyFor(device.Thumbprint())),
)
```

Each request is then signed with the device's private key (a `DPoP` header), so a copy of the
publishable key is useless anywhere else. `NewDeviceKey` holds a P-256 key in memory;
`device.Signer()` is its `*ecdsa.PrivateKey`, to store and give back to `DeviceKeyFrom`. Better,
where the platform has a key store or a hardware module, make the key there and wrap it:
`detoxify.DeviceKeyFrom(signer)` takes any `crypto.Signer` with a P-256 public key, so the private
half need never be readable at all. An error from the signer is returned as the call's error.

A publishable key cannot be revoked alone. Deleting the API key that minted them stops all of
them within five minutes. The console's Usage page lists each publishable key, what it used and
how often it was refused.

## Long texts

The API takes up to 12,000 characters in one request (`detoxify.MaxTextLength`), and fewer for
some models: `detoxify.MaxTextLengthOf(model)` is a model's own limit. They are counted
in UTF-16 code units, not as `len` counts a Go string's bytes: a character above U+FFFF (most
emoji) counts 2 and every other character 1. A longer text is sent as several requests, one after
another, each cut after a sentence where one ends in reach, otherwise after a word.

- `Analyze(ctx, text)` returns one result: for each score the model returns, the highest among the
  segments. A text is as toxic as its worst part.
- `AnalyzeSegments(ctx, text)` returns a slice with one result for each segment, in order. It is
  always a slice, of one result for a text that fits in one request.

```go
results, err := client.AnalyzeSegments(ctx, longText)
if err != nil {
	return err
}
for index, result := range results {
	fmt.Println(index, result.Scores.Toxicity)
}
```

Each segment is a request of its own: it is charged, retried and cached as one. If a segment
fails, its error is returned and the rest are not sent. With `WithSplitLongTexts(false)` a long
text is sent whole and the API refuses it with an `*InvalidRequestError`.

## Asynchronous calls and webhooks

`Analyze` waits for the scores. `Submit` does not: it hands the text over and returns at once
with the id its result will have. When the text has been scored, every webhook you gave that
environment in the console is sent the result. Asynchronous calls need a paid plan and your API
key (server mode), and cost what the same `Analyze` costs, once scored.

```go
submission, err := client.Submit(ctx, "You are a wonderful person", "production")
if err != nil {
	return err
}
id := submission.ID
```

The environment is one of your account's environments; `detoxify.Model(name)` can be given too.
Nothing is read from or kept in the cache. `Submit` sends the text whole, so one longer than the
model takes is refused by the API. For those, `SubmitLarge` cuts the text as `Analyze` does and
returns a slice, one submission for each segment, each with its own id and its own delivery. If a
segment is refused its error is returned and the rest are not sent; the ones already taken stay
taken.

### Fetching a result

```go
result, err := client.GetResult(ctx, id)
if err != nil {
	return err
}
switch result.Status {
case detoxify.StatusCompleted:
	fmt.Println(result.Result.Scores.Toxicity)
case detoxify.StatusFailed:
	fmt.Println(result.Error.Code)
default:
	// detoxify.StatusPending: not scored yet.
}
```

A result is kept for three days after your last call for it. After that, or for an id that is
not yours, `GetResult` returns a `*detoxify.Error` whose `Code` is `not_found`. Fetching is free.

With no webhook to receive it (a script, a test), wait for it:

```go
result, err := client.WaitForResult(ctx, id, detoxify.WaitTimeout(30*time.Second))
```

It asks at once, then after half a second, doubling to five seconds between asks, and returns
the result once it is completed or failed. If the waits would pass the timeout (60 seconds unless
you say) it returns a `*detoxify.Error` whose `Code` is `wait_timeout`; the result may still
come. Cancelling `ctx` ends the wait too.

### Receiving a webhook

Each delivery is signed with the webhook's secret (`whsec_…`, shown once in the console when
you add the webhook). `VerifyWebhook` checks the signature and the delivery's age, and returns
what it says. Give it the body exactly as it arrived, before any JSON parsing:

```go
http.HandleFunc("POST /webhooks/detoxify", func(w http.ResponseWriter, r *http.Request) {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 1<<20))
	if err != nil {
		http.Error(w, "the body could not be read", http.StatusBadRequest)
		return
	}
	event, err := detoxify.VerifyWebhook(os.Getenv("DETOXIFY_WEBHOOK_SECRET"), r.Header, body)
	var failure *detoxify.Error
	if errors.As(err, &failure) && failure.Code == "invalid_webhook" {
		http.Error(w, "not a genuine delivery", http.StatusBadRequest)
		return
	} else if err != nil {
		http.Error(w, "the webhook is not set up", http.StatusInternalServerError)
		return
	}

	w.WriteHeader(http.StatusNoContent) // Answer within 10 seconds; do the work afterwards.

	go func() {
		switch event.Type {
		case detoxify.EventCompleted:
			log.Println(event.ResultID, event.Result.Scores.Toxicity)
		case detoxify.EventFailed:
			log.Println(event.ResultID, event.Error.Code)
		}
	}()
})
```

`event.ID` is the same on every retry of a delivery, so drop one you have already handled.
`event.ResultID` is the id `Submit` answered with. It never carries the text. To find the text
without keeping the ids you were given, compute the id from the text:

```go
id := detoxify.ResultID(text, "") // or detoxify.ResultID(text, "unbiased")
```

`ResultID` and `VerifyWebhook` are functions of the package: they need no client and no key.
`VerifyWebhook` takes the headers as an `http.Header` or a map of your own, and the body as bytes
or a string. `detoxify.WebhookTolerance(d)` changes how old a delivery may be (five minutes).

## Errors

Every other error `Analyze`, `AnalyzeSegments`, `CreatePublishableKey` or one of the asynchronous
calls returns is a `*detoxify.Error` (apart from what your own key function or device key
returned), with:

- `Code`: the API's stable error code (empty for a network problem; `invalid_configuration` for
  a setup the client refuses, `wait_timeout` and `invalid_webhook` as above);
- `Status`: the HTTP status (0 if no response arrived);
- `Message`: for people, and it may change;
- `Details`: per-field problems, on `invalid_request`;
- `HelpURL`: where to subscribe, pay or sign up;
- `RetryAfter`: how long the API asked to wait, if it said.

Each kind of problem has its own type, with the same fields, matched with `errors.As`:

| Type                       | When                                                                                                                                |
| -------------------------- | ----------------------------------------------------------------------------------------------------------------------------------- |
| `*InvalidRequestError`     | The text is empty or too long (`invalid_request`, `payload_too_large`).                                                             |
| `*AuthenticationError`     | The key was not accepted, or a publishable key has expired.                                                                         |
| `*PermissionDeniedError`   | A publishable key used outside its locks, or a model or an asynchronous call the plan lacks (`model_not_allowed`, `plan_required`). |
| `*QuotaExceededError`      | The month, the anonymous day or a publishable key's units are used up.                                                              |
| `*AccountSuspendedError`   | Unpaid usage must be paid first. See `HelpURL`.                                                                                     |
| `*RateLimitError`          | Too many requests in a short time.                                                                                                  |
| `*ServiceUnavailableError` | The service could not answer right now.                                                                                             |
| `*NetworkError`            | The API could not be reached, or did not answer in time.                                                                            |

A code newer than this client arrives as a plain `*detoxify.Error`, and every kind also matches
`errors.As(err, &e)` with `var e *detoxify.Error`.

```go
result, err := client.Analyze(ctx, text)
var quota *detoxify.QuotaExceededError
if errors.As(err, &quota) {
	log.Printf("More at %s", quota.HelpURL)
} else if err != nil {
	return err
}
```

## Retries

These are retried up to `WithMaxRetries` times:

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
without calling the API or being charged. It keeps up to `MaxSize` results (the least recently used
go first), each for `MaxAge` after it was fetched, however often it is read. A `MaxAge` of 0 means
the default, six hours; a negative one keeps results until they are pushed out. Errors are never
kept, and every call gets its own copy of a result.

The cache belongs to the client, so keep one client and reuse it. A request's text can be up to
12,000 characters, so at the default size the cache holds a few tens of megabytes at most. Turn it
off with `WithCache(nil)` (or a `MaxSize` of 0).

### A shared cache: Redis, PostgreSQL, MariaDB and others

Memory is per process. To share results between processes or servers, give the client a store
with `WithCacheStore`. The client then keeps results there, in place of memory. You pass a
connection you already have; this module depends on no driver.

For Redis, write the two commands with your own client. With
[go-redis](https://github.com/redis/go-redis):

```go
rdb := redis.NewClient(&redis.Options{Addr: "localhost:6379"})

store := detoxify.NewRedisStore(detoxify.RedisOptions{
	Get: func(ctx context.Context, key string) (string, error) {
		return rdb.Get(ctx, key).Result()
	},
	Set: func(ctx context.Context, key, value string, ttl time.Duration) error {
		return rdb.Set(ctx, key, value, ttl).Err()
	},
	NotFound: redis.Nil, // what Get returns when there is nothing under the key
})
client := detoxify.New(detoxify.WithCacheStore(store))
```

It works the same with a cluster client, and with Valkey, KeyDB and Dragonfly. `NotFound` is
matched with `errors.Is`. A client with no such error value (rueidis has `IsRedisNil(err)`) can
return `detoxify.ErrCacheMiss` from `Get` instead.

For a database, pass a `*sql.DB`:

```go
db, err := sql.Open("pgx", os.Getenv("DATABASE_URL"))

store := detoxify.NewSQLStore(db, detoxify.SQLOptions{
	Dialect: detoxify.DialectPostgres, // or DialectMySQL (MariaDB too), DialectSQLite
})
err = store.CreateTable(ctx) // once; or put store.Statements().CreateTable in a migration
client := detoxify.New(detoxify.WithCacheStore(store))
```

It works with any `database/sql` driver for PostgreSQL, MariaDB, MySQL or SQLite. It uses one
table, `detoxify_cache` (`Table` names another), and never creates it unasked. Rows past their
time are never read; call `store.PurgeExpired(ctx)` from a scheduled job to delete them.

What a store holds:

- **The key is a hash, never the text**: `detoxify:v4:` and the SHA-256 of the API's address,
  the model and the text. A call that names no model has the key of one that names `detoxify`.
  The value is the scores as JSON.
- **Every Detoxify client uses the same keys and values**, so services in different languages
  share one store.
- **A result is kept six hours** from when it was fetched. `TTL` on either store changes that.

A store never fails a call. If a read fails, or takes longer than the cache timeout (250
milliseconds unless `WithCacheTimeout` says otherwise), the client calls the API; if a write does,
the result is not kept. The limit is the deadline of the context the store is given, and the
client stops waiting then even if the store ignores its context. Pass `WithCacheErrorHandler` to
hear of it:

```go
client := detoxify.New(
	detoxify.WithCacheStore(store),
	detoxify.WithCacheTimeout(100*time.Millisecond),
	detoxify.WithCacheErrorHandler(func(operation detoxify.CacheOperation, err error) {
		log.Printf("detoxify cache %s: %v", operation, err)
	}),
)
```

Anything else is a type with two methods:

```go
type memcachedStore struct{ mc *memcache.Client }

func (s memcachedStore) Get(ctx context.Context, key string) (string, bool, error) {
	item, err := s.mc.Get(key)
	if errors.Is(err, memcache.ErrCacheMiss) {
		return "", false, nil // nothing there is not an error
	}
	if err != nil {
		return "", false, err
	}
	return string(item.Value), true, nil
}

func (s memcachedStore) Set(ctx context.Context, key, value string, ttl time.Duration) error {
	return s.mc.Set(&memcache.Item{Key: key, Value: []byte(value), Expiration: int32(ttl / time.Second)})
}

client := detoxify.New(detoxify.WithCacheStore(memcachedStore{mc}))
```

The stores are tested against a real Redis, PostgreSQL, MariaDB and SQLite in `storetest/`, a
module of its own, so that the drivers those tests need are not dependencies of this one. Run them
with `go test ./...` there; each server's tests are skipped unless `DETOXIFY_TEST_REDIS_URL`,
`DETOXIFY_TEST_POSTGRES_URL` or `DETOXIFY_TEST_MYSQL_URL` names one.
