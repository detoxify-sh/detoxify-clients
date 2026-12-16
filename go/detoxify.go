// Package detoxify is the Go client for the Detoxify API: toxicity scores for any text, from
// one call.
//
//	client := detoxify.New() // reads DETOXIFY_API_KEY
//	result, err := client.Analyze(ctx, "You are a wonderful person")
//
// Calls that may succeed when repeated (rate limits, a busy or briefly unavailable service,
// network failures) are retried, waiting as the API asks or backing off. A call the API
// served but whose answer was lost on the way back is charged again when retried.
//
// Results are cached in memory (see WithCache), or in a store processes share (see
// WithCacheStore); errors never are. A Client is safe for
// concurrent use; keep one and reuse it.
//
// A text longer than one request takes (MaxTextLength) is sent in segments (see
// WithSplitLongTexts and AnalyzeSegments).
//
// In an app on someone's device, never use your API key. Your server mints a short-lived
// publishable key (CreatePublishableKey), and the app uses that:
//
//	client := detoxify.New(
//		detoxify.WithPublishableKeyFunc(fetchKeyFromYourServer),
//	)
//
// A client given a publishable key is in client mode without being told; WithMode is there to
// say otherwise.
package detoxify

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"math/rand/v2"
	"net/http"
	"os"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
)

// DefaultBaseURL is the API's address.
const DefaultBaseURL = "https://api.detoxify.sh"

// Defaults for the options.
const (
	DefaultTimeout    = 30 * time.Second
	DefaultMaxRetries = 2
)

// The longest wait a Retry-After can ask for; a longer one is waited this long.
const maxRetryAfter = 60 * time.Second

// An answer larger than this is not the API's; reading it whole would only cost memory.
const maxResponseBytes = 1 << 20

// Scores are probabilities from 0 to 1 that the text is each of these.
type Scores struct {
	Toxicity       float64 `json:"toxicity"`
	SevereToxicity float64 `json:"severe_toxicity"`
	Obscene        float64 `json:"obscene"`
	Threat         float64 `json:"threat"`
	Insult         float64 `json:"insult"`
	IdentityAttack float64 `json:"identity_attack"`
}

// AnalyzeResult is what Analyze returns, and AnalyzeSegments for each segment.
type AnalyzeResult struct {
	// Model is the model that produced the scores.
	Model  string `json:"model"`
	Scores Scores `json:"scores"`
}

// Client calls the Detoxify API. Make one with New.
type Client struct {
	mode Mode
	// A setting New refused. New returns no error, so every call returns this one instead,
	// before anything is sent.
	configErr error
	baseURL   string
	apiKey    string
	// Client mode: how to get a publishable key, and what signs each request.
	keyFunc   PublishableKeyFunc
	deviceKey *DeviceKey
	// keyMu guards the publishable key in use and the fetch of the next one.
	keyMu          sync.Mutex
	publishableKey string
	keyFetch       *keyFetch

	timeout    time.Duration
	maxRetries int
	splitLong  bool
	httpClient *http.Client
	userAgent  string
	cache      *lru[string, AnalyzeResult] // nil: off, or a store is used
	// store, when set, keeps the results in place of cache.
	store        CacheStore
	cacheTimeout time.Duration
	onCacheError func(CacheOperation, error)
	sleep        func(context.Context, time.Duration) error
	now          func() time.Time
}

// An Option configures a Client.
type Option func(*settings)

type settings struct {
	mode           Mode
	apiKey         *string
	publishableKey string
	keyFunc        PublishableKeyFunc
	deviceKey      *DeviceKey
	baseURL        string
	timeout        time.Duration
	maxRetries     int
	splitLong      bool
	cache          *CacheOptions
	store          CacheStore
	cacheTimeout   time.Duration
	onCacheError   func(CacheOperation, error)
	httpClient     *http.Client
	sleep          func(context.Context, time.Duration) error
	now            func() time.Time
}

// WithAPIKey sets the API key (dtx_…), in server mode. Without this option the key is read
// from the DETOXIFY_API_KEY environment variable. An empty key calls without one, whatever
// the environment holds; calls without a key get the small anonymous allowance. In client
// mode an API key is refused (see WithMode).
func WithAPIKey(key string) Option {
	return func(s *settings) { s.apiKey = &key }
}

// WithBaseURL sets the API's address. The default is DefaultBaseURL.
func WithBaseURL(url string) Option {
	return func(s *settings) { s.baseURL = url }
}

// WithTimeout sets how long one attempt may take. The default is 30 seconds. To bound a
// whole call, retries and waits included, give Analyze a context with a deadline.
func WithTimeout(timeout time.Duration) Option {
	return func(s *settings) { s.timeout = timeout }
}

// WithMaxRetries sets how many times a call that may succeed if retried is retried. The
// default is 2; 0 makes one attempt only.
func WithMaxRetries(n int) Option {
	return func(s *settings) { s.maxRetries = n }
}

// WithCache sets how recent results are kept in memory, so analyzing the same text again
// neither calls the API nor is charged. The default keeps 1,000 results, each for six hours.
// WithCache(nil), or a MaxSize of 0, turns it off. To keep results somewhere processes can
// share, see WithCacheStore.
func WithCache(cache *CacheOptions) Option {
	return func(s *settings) {
		s.store = nil
		if cache == nil {
			s.cache = &CacheOptions{}
			return
		}
		copied := *cache
		s.cache = &copied
	}
}

// WithSplitLongTexts sets whether a text longer than the API takes in one request
// (MaxTextLength) is sent as several, cut between sentences where it can be. The default is
// true. Each segment is a request of its own, and is charged as one. With false a long text
// is sent whole and the API refuses it (*InvalidRequestError).
func WithSplitLongTexts(split bool) Option {
	return func(s *settings) { s.splitLong = split }
}

// WithHTTPClient sets the *http.Client to send requests with (for a proxy, or custom
// transport). The default is http.DefaultClient. Its own Timeout, if set, also applies.
func WithHTTPClient(client *http.Client) Option {
	return func(s *settings) { s.httpClient = client }
}

// withSleep replaces how the client waits before a retry. For tests.
func withSleep(sleep func(context.Context, time.Duration) error) Option {
	return func(s *settings) { s.sleep = sleep }
}

// withNow replaces the clock the cache measures age by. For tests.
func withNow(now func() time.Time) Option {
	return func(s *settings) { s.now = now }
}

// New returns a Client. It panics on a setting that cannot work (a negative MaxRetries, a
// timeout or cache timeout that is not positive, a negative cache size), as those are
// mistakes in the code calling it rather than conditions to handle.
//
// A key in the wrong place is not a panic, because keys come from configuration that is
// often right on one machine and wrong on the next: an API key in client mode, or a
// publishable key in server mode. The client is still
// returned, and every call on it returns an *Error with the code "invalid_configuration"
// before anything is sent.
func New(options ...Option) *Client {
	s := settings{
		baseURL:      DefaultBaseURL,
		timeout:      DefaultTimeout,
		maxRetries:   DefaultMaxRetries,
		splitLong:    true,
		cache:        &CacheOptions{MaxSize: DefaultCacheMaxSize},
		cacheTimeout: DefaultCacheTimeout,
		httpClient:   http.DefaultClient,
		sleep:        sleepFor,
		now:          time.Now,
	}
	for _, option := range options {
		option(&s)
	}
	if s.maxRetries < 0 {
		panic("detoxify: MaxRetries must be 0 or more")
	}
	if s.timeout <= 0 {
		panic("detoxify: Timeout must be more than 0")
	}
	if s.cache.MaxSize < 0 {
		panic("detoxify: CacheOptions.MaxSize must be 0 or more")
	}
	if s.cacheTimeout <= 0 {
		panic("detoxify: the cache timeout must be more than 0")
	}
	if s.httpClient == nil {
		s.httpClient = http.DefaultClient
	}

	// No mode given: a publishable key, a way to fetch one or a device key means client mode.
	if s.mode == "" {
		s.mode = ModeServer
		if s.publishableKey != "" || s.keyFunc != nil || s.deviceKey != nil {
			s.mode = ModeClient
		}
	}

	client := &Client{
		mode:       s.mode,
		baseURL:    strings.TrimRight(s.baseURL, "/"),
		timeout:    s.timeout,
		maxRetries: s.maxRetries,
		splitLong:  s.splitLong,
		httpClient: s.httpClient,
		userAgent: fmt.Sprintf("detoxify-sh-go/%s (go/%s)",
			Version, strings.TrimPrefix(runtime.Version(), "go")),
		sleep:        s.sleep,
		now:          s.now,
		store:        s.store,
		cacheTimeout: s.cacheTimeout,
		onCacheError: s.onCacheError,
	}
	if s.store == nil && s.cache.MaxSize > 0 {
		maxAge := s.cache.MaxAge
		if maxAge == 0 {
			maxAge = DefaultCacheMaxAge
		}
		client.cache = newLRU[string, AnalyzeResult](s.cache.MaxSize, maxAge, s.now)
	}

	switch s.mode {
	case ModeClient:
		// The environment is not read at all: an app may have been built or started with a
		// server's variable set.
		switch {
		case s.apiKey != nil && *s.apiKey != "":
			client.configErr = configurationError(
				"An API key must not be used in client mode: anyone using the app could read it. " +
					"Mint a publishable key on your server (CreatePublishableKey) and give it " +
					"with WithPublishableKey or WithPublishableKeyFunc.")
		case s.publishableKey != "":
			if err := checkPublishableKey(s.publishableKey); err != nil {
				client.configErr = err
				break
			}
			client.publishableKey = s.publishableKey
		}
		client.keyFunc = s.keyFunc
		client.deviceKey = s.deviceKey
	case ModeServer:
		apiKey := os.Getenv("DETOXIFY_API_KEY")
		if s.apiKey != nil {
			apiKey = *s.apiKey
		}
		switch {
		case strings.HasPrefix(apiKey, publishableKeyPrefix):
			client.configErr = configurationError(
				"A publishable key is for client mode: give it with WithPublishableKey, " +
					"not as the API key.")
		case s.publishableKey != "" || s.keyFunc != nil || s.deviceKey != nil:
			client.configErr = configurationError(
				"WithPublishableKey, WithPublishableKeyFunc and WithDeviceKey are for client " +
					"mode: drop WithMode(ModeServer).")
		default:
			client.apiKey = apiKey
		}
	default:
		client.configErr = configurationError("The mode must be ModeServer or ModeClient.")
	}
	return client
}

// Analyze scores one piece of text. An error is an *Error or one of its kinds (see Error),
// except that when ctx is done the error is ctx.Err(), as from net/http. Cancelling ctx also
// cuts short any wait before a retry.
//
// A text too long for one request is sent in segments (see WithSplitLongTexts), and each
// score is the highest among them: a text is as toxic as its worst part. Use AnalyzeSegments
// for each segment's own scores.
func (c *Client) Analyze(ctx context.Context, text string) (*AnalyzeResult, error) {
	results, err := c.AnalyzeSegments(ctx, text)
	if err != nil {
		return nil, err
	}
	// The results are this call's own copies, so the first can carry the answer.
	result := &results[0]
	for _, other := range results[1:] {
		result.Scores.Toxicity = max(result.Scores.Toxicity, other.Scores.Toxicity)
		result.Scores.SevereToxicity = max(result.Scores.SevereToxicity, other.Scores.SevereToxicity)
		result.Scores.Obscene = max(result.Scores.Obscene, other.Scores.Obscene)
		result.Scores.Threat = max(result.Scores.Threat, other.Scores.Threat)
		result.Scores.Insult = max(result.Scores.Insult, other.Scores.Insult)
		result.Scores.IdentityAttack = max(result.Scores.IdentityAttack, other.Scores.IdentityAttack)
	}
	return result, nil
}

// AnalyzeSegments scores a text segment by segment: one result for each segment it was sent
// in, in order. It is always a slice, of one result when the text fits in one request (or
// WithSplitLongTexts is off). Segments are sent one after another; the first error is
// returned, with no results, and nothing more is sent. Errors and ctx are as for Analyze.
func (c *Client) AnalyzeSegments(ctx context.Context, text string) ([]AnalyzeResult, error) {
	if c.configErr != nil {
		return nil, c.configErr
	}
	segments := []string{text}
	if c.splitLong {
		segments = segmentsOf(text, MaxTextLength)
	}
	results := make([]AnalyzeResult, 0, len(segments))
	for _, segment := range segments {
		result, err := c.analyzeOne(ctx, segment)
		if err != nil {
			return nil, err
		}
		results = append(results, *result)
	}
	return results, nil
}

// analyzeOne scores one request's worth of text: from the cache, or from the API with
// retries.
func (c *Client) analyzeOne(ctx context.Context, text string) (*AnalyzeResult, error) {
	key := ""
	if c.store != nil {
		key = CacheKey(c.baseURL, text)
		if cached := c.fromStore(ctx, key); cached != nil {
			return cached, nil
		}
	} else if c.cache != nil {
		// AnalyzeResult holds only values, so handing out a copy of the cached one leaves the
		// cache untouched by whatever the caller does with it.
		if cached, ok := c.cache.get(text); ok {
			return &cached, nil
		}
	}
	body, err := json.Marshal(struct {
		Text string `json:"text"`
	}{text})
	if err != nil {
		return nil, err
	}
	result, err := call(ctx, c, "/v1/analyze", body, readResult)
	if err != nil {
		return nil, err
	}
	if c.store != nil {
		c.toStore(ctx, key, result)
	} else if c.cache != nil {
		c.cache.set(text, *result)
	}
	return result, nil
}

// call makes one call to the API: its attempts, the waits between them, and one change of
// publishable key. It is a function because a method cannot have a type parameter.
func call[T any](
	ctx context.Context, c *Client, path string, body []byte, read func([]byte) *T,
) (*T, error) {
	address := c.baseURL + path
	refreshed := false
	for retry := 0; ; {
		credential, err := c.credential(ctx)
		if err != nil {
			return nil, err
		}
		proof := ""
		if credential != "" && c.deviceKey != nil {
			// A new proof for each attempt, retries included. Signed before the attempt's
			// timer starts: it is ours to do, not the API's to answer.
			proof, err = c.deviceKey.proof(http.MethodPost, address, credential, c.now())
			if err != nil {
				return nil, fmt.Errorf("detoxify: signing the request with the device key: %w", err)
			}
		}

		result, failure, retryable := attempt(ctx, c, address, body, credential, proof, read)
		if result != nil {
			return result, nil
		}
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		// An expired publishable key is not a failure to wait out: get another and send the
		// request again at once. Once for each call, so a server handing out dead keys ends in
		// its error, not in a loop.
		if failure.Code == "publishable_key_expired" && c.keyFunc != nil && credential != "" && !refreshed {
			refreshed = true
			if err := c.replaceKey(ctx, credential); err != nil {
				return nil, err
			}
			continue
		}
		if !retryable || retry >= c.maxRetries {
			return nil, errorFor(failure)
		}

		wait := failure.RetryAfter
		if !failure.retryAfterGiven {
			seconds := 0.5 * math.Pow(2, float64(retry)) * (0.5 + rand.Float64())
			wait = time.Duration(seconds * float64(time.Second))
		}
		if err := c.sleep(ctx, min(wait, maxRetryAfter)); err != nil {
			return nil, err
		}
		retry++
	}
}

// attempt makes one request. It returns the result, or the error and whether a retry may
// succeed.
func attempt[T any](
	ctx context.Context, c *Client, address string, body []byte, credential, proof string,
	read func([]byte) *T,
) (*T, *Error, bool) {
	// The timeout covers reading the body too, so a server that sends headers and then stalls
	// is still cut off.
	attemptCtx, cancel := context.WithTimeout(ctx, c.timeout)
	defer cancel()

	request, err := http.NewRequestWithContext(
		attemptCtx, http.MethodPost, address, bytes.NewReader(body))
	if err != nil {
		// A base URL that cannot be parsed is the caller's mistake and fails the same way
		// every time.
		return nil, &Error{Message: "The base URL is not valid.", cause: err}, false
	}
	request.Header.Set("Accept", "application/json")
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("User-Agent", c.userAgent)
	if credential != "" {
		request.Header.Set("Authorization", "Bearer "+credential)
	}
	if proof != "" {
		request.Header.Set("DPoP", proof)
	}

	response, err := c.httpClient.Do(request)
	var raw []byte
	if err == nil {
		raw, err = io.ReadAll(io.LimitReader(response.Body, maxResponseBytes))
		response.Body.Close()
	}
	if err != nil {
		message := "The API could not be reached."
		if attemptCtx.Err() == context.DeadlineExceeded && ctx.Err() == nil {
			message = fmt.Sprintf("The API did not answer within %s.", c.timeout)
		}
		return nil, &Error{Message: message, cause: err}, true
	}

	status := response.StatusCode
	retryAfter, retryAfterGiven := parseRetryAfter(response.Header.Get("Retry-After"), c.now())

	if status == http.StatusOK {
		if result := read(raw); result != nil {
			return result, nil, false
		}
		return nil, unexpected(status, retryAfter, retryAfterGiven), false
	}

	failure := readError(raw)
	if failure == nil {
		// Not the API's answer: most likely a proxy's page. A 502 to 504 from a proxy is as
		// passing as the API's own.
		return nil, unexpected(status, retryAfter, retryAfterGiven), status >= 502 && status <= 504
	}
	failure.Status = status
	failure.RetryAfter = retryAfter
	failure.retryAfterGiven = retryAfterGiven
	return nil, failure, retriedCodes[failure.Code]
}

// Codes that may succeed if the same call is made again.
var retriedCodes = map[string]bool{
	"rate_limited":         true,
	"overloaded":           true,
	"auth_unavailable":     true,
	"metering_unavailable": true,
	"analysis_failed":      true,
	"analysis_timeout":     true,
}

func unexpected(status int, retryAfter time.Duration, given bool) *Error {
	return &Error{
		Code:            "unexpected_response",
		Status:          status,
		Message:         fmt.Sprintf("The API answered with an unexpected response (HTTP %d).", status),
		RetryAfter:      retryAfter,
		retryAfterGiven: given,
	}
}

// readResult decodes a 200's body, or returns nil if it lacks any field the contract
// promises. Pointers tell a missing score from a score of 0; fields it does not know are
// ignored.
func readResult(raw []byte) *AnalyzeResult {
	var decoded struct {
		Model  *string `json:"model"`
		Scores *struct {
			Toxicity       *float64 `json:"toxicity"`
			SevereToxicity *float64 `json:"severe_toxicity"`
			Obscene        *float64 `json:"obscene"`
			Threat         *float64 `json:"threat"`
			Insult         *float64 `json:"insult"`
			IdentityAttack *float64 `json:"identity_attack"`
		} `json:"scores"`
	}
	if json.Unmarshal(raw, &decoded) != nil || decoded.Model == nil || decoded.Scores == nil {
		return nil
	}
	s := decoded.Scores
	for _, score := range []*float64{
		s.Toxicity, s.SevereToxicity, s.Obscene, s.Threat, s.Insult, s.IdentityAttack,
	} {
		if score == nil {
			return nil
		}
	}
	return &AnalyzeResult{
		Model: *decoded.Model,
		Scores: Scores{
			Toxicity:       *s.Toxicity,
			SevereToxicity: *s.SevereToxicity,
			Obscene:        *s.Obscene,
			Threat:         *s.Threat,
			Insult:         *s.Insult,
			IdentityAttack: *s.IdentityAttack,
		},
	}
}

// readError decodes the API's error shape, { error: { code, message, details?, help_url? } },
// or returns nil if the body is not that.
func readError(raw []byte) *Error {
	var decoded struct {
		Error *struct {
			Code    *string           `json:"code"`
			Message *string           `json:"message"`
			Details []json.RawMessage `json:"details"`
			HelpURL *string           `json:"help_url"`
		} `json:"error"`
	}
	if json.Unmarshal(raw, &decoded) != nil || decoded.Error == nil ||
		decoded.Error.Code == nil || decoded.Error.Message == nil {
		return nil
	}
	failure := &Error{Code: *decoded.Error.Code, Message: *decoded.Error.Message}
	if decoded.Error.HelpURL != nil {
		failure.HelpURL = *decoded.Error.HelpURL
	}
	if decoded.Error.Details != nil {
		failure.Details = []ErrorDetail{}
		for _, item := range decoded.Error.Details {
			// A detail that is not an object is skipped rather than failing the whole error,
			// whose code and message are what matter.
			var detail struct {
				Path    any `json:"path"`
				Message any `json:"message"`
			}
			if json.Unmarshal(item, &detail) != nil || string(bytes.TrimSpace(item)) == "null" {
				continue
			}
			failure.Details = append(failure.Details, ErrorDetail{
				Path:    stringOf(detail.Path),
				Message: stringOf(detail.Message),
			})
		}
	}
	return failure
}

func stringOf(value any) string {
	switch value := value.(type) {
	case string:
		return value
	case nil:
		return ""
	default:
		return fmt.Sprint(value)
	}
}

// parseRetryAfter reads Retry-After in either form it may take: seconds, or an HTTP date.
func parseRetryAfter(value string, now time.Time) (time.Duration, bool) {
	value = strings.TrimSpace(value)
	if value == "" {
		return 0, false
	}
	if seconds, err := strconv.ParseUint(value, 10, 64); err == nil {
		// Any wait is capped at a minute before it is used, so a value too large to be a
		// Duration needs only to stay large, not exact.
		return time.Duration(min(seconds, math.MaxInt32)) * time.Second, true
	}
	if at, err := http.ParseTime(value); err == nil {
		// Whole seconds, rounded up, as the other form is.
		seconds := math.Max(0, math.Ceil(at.Sub(now).Seconds()))
		return time.Duration(seconds) * time.Second, true
	}
	return 0, false
}

func sleepFor(ctx context.Context, wait time.Duration) error {
	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case <-timer.C:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}
