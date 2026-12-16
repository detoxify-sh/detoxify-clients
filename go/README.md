# detoxify.sh/go

The Go client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from one
call. It needs Go 1.25 or later and has no dependencies beyond the standard library.

```sh
go get detoxify.sh/go@v1.0.2
```

```go
import detoxify "detoxify.sh/go"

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
`Insult` and `IdentityAttack`. Your application chooses the thresholds.

## Configuration

```go
client := detoxify.New(
	detoxify.WithAPIKey("dtx_…"),                    // default: $DETOXIFY_API_KEY; "" calls without a key
	detoxify.WithBaseURL("https://api.detoxify.sh"), // the default
	detoxify.WithTimeout(30*time.Second),            // per attempt
	detoxify.WithMaxRetries(2),                      // 0 makes one attempt only
	detoxify.WithSplitLongTexts(true),               // the default; see Long texts
	detoxify.WithHTTPClient(http.DefaultClient),     // the default
	// The default; nil (or MaxSize: 0) turns it off.
	detoxify.WithCache(&detoxify.CacheOptions{MaxSize: 1000, MaxAge: 6 * time.Hour}),
)
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. Keep the key on your server.

A `Client` is safe for concurrent use: make one and share it. `Analyze` stops when its context is
done, including during a wait before a retry, and then returns `ctx.Err()`. To bound a whole call,
retries included, give it a context with a deadline.

## Long texts

The API takes up to 20,000 characters in one request (`detoxify.MaxTextLength`). They are counted
in UTF-16 code units, not as `len` counts a Go string's bytes: a character above U+FFFF (most
emoji) counts 2 and every other character 1. A longer text is sent as several requests, one after
another, each cut after a sentence where one ends in reach, otherwise after a word.

- `Analyze(ctx, text)` returns one result: for each score, the highest among the segments. A text
  is as toxic as its worst part.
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

## Errors

Every other error `Analyze` or `AnalyzeSegments` returns is a `*detoxify.Error`, with:

- `Code`: the API's stable error code (empty for a network problem);
- `Status`: the HTTP status (0 if no response arrived);
- `Message`: for people, and it may change;
- `Details`: per-field problems, on `invalid_request`;
- `HelpURL`: where to subscribe, pay or sign up;
- `RetryAfter`: how long the API asked to wait, if it said.

Each kind of problem has its own type, with the same fields, matched with `errors.As`:

| Type                       | When                                                                    |
| -------------------------- | ----------------------------------------------------------------------- |
| `*InvalidRequestError`     | The text is empty or too long (`invalid_request`, `payload_too_large`). |
| `*AuthenticationError`     | The API key was not accepted.                                           |
| `*QuotaExceededError`      | The free plan's month, or the anonymous day, is used up. See `HelpURL`. |
| `*AccountSuspendedError`   | Unpaid usage must be paid first. See `HelpURL`.                         |
| `*RateLimitError`          | Too many requests in a short time.                                      |
| `*ServiceUnavailableError` | The service could not answer right now.                                 |
| `*NetworkError`            | The API could not be reached, or did not answer in time.                |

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
20,000 characters, so at the default size the cache holds a few tens of megabytes at most. Turn it
off with `WithCache(nil)` (or a `MaxSize` of 0).
