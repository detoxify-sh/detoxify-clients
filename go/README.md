# detoxify.sh/go

The Go client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from one
call. It needs Go 1.25 or later and has no dependencies beyond the standard library.

```sh
go get detoxify.sh/go@v1.1.1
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
	detoxify.WithMode(detoxify.ModeServer),          // the default, unless given a publishable key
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
anonymous and limited to a few a day. Keep the key on your server. In a browser, or in an app on
someone's device, use a publishable key instead: see the next section.

A `Client` is safe for concurrent use: make one and share it. `Analyze` stops when its context is
done, including during a wait before a retry, and then returns `ctx.Err()`. To bound a whole call,
retries included, give it a context with a deadline.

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

Every other error `Analyze`, `AnalyzeSegments` or `CreatePublishableKey` returns is a
`*detoxify.Error` (apart from what your own key function or device key returned), with:

- `Code`: the API's stable error code (empty for a network problem; `invalid_configuration` for
  a setup the client refuses);
- `Status`: the HTTP status (0 if no response arrived);
- `Message`: for people, and it may change;
- `Details`: per-field problems, on `invalid_request`;
- `HelpURL`: where to subscribe, pay or sign up;
- `RetryAfter`: how long the API asked to wait, if it said.

Each kind of problem has its own type, with the same fields, matched with `errors.As`:

| Type                       | When                                                                    |
| -------------------------- | ----------------------------------------------------------------------- |
| `*InvalidRequestError`     | The text is empty or too long (`invalid_request`, `payload_too_large`). |
| `*AuthenticationError`     | The key was not accepted, or a publishable key has expired.             |
| `*PermissionDeniedError`   | A publishable key used from an origin or device it is not locked to.    |
| `*QuotaExceededError`      | The month, the anonymous day or a publishable key's units are used up.  |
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
