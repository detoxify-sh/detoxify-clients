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
// A text can also be handed over to be scored later (Submit), its result fetched by id
// (GetResult, WaitForResult) or sent to your webhook (VerifyWebhook checks a delivery).
//
// The API has more than one model. WithModel names one for every call and Model for one
// call; with neither, the API's default model ("original") scores the text.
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

// The model that scores a request naming none.
const originalModel = "original"

// modelOrDefault is the model a cache keeps a result under: a request that names no model
// and one that names the default are one request to the API.
func modelOrDefault(model string) string {
	if model == "" {
		return originalModel
	}
	return model
}

// Scores are probabilities from 0 to 1 that the text is each of these. Which there are
// depends on the model: the default model ("original") has the first six, "unbiased" has all
// seven, and another may have only Toxicity. A score the answer does not have is nil.
type Scores struct {
	Toxicity       float64  `json:"toxicity"`
	SevereToxicity *float64 `json:"severe_toxicity,omitempty"`
	Obscene        *float64 `json:"obscene,omitempty"`
	Threat         *float64 `json:"threat,omitempty"`
	Insult         *float64 `json:"insult,omitempty"`
	IdentityAttack *float64 `json:"identity_attack,omitempty"`
	SexualExplicit *float64 `json:"sexual_explicit,omitempty"`
}

// The API's names for the scores a model may leave out, in the order of optional.
var optionalScores = [...]string{
	"severe_toxicity", "obscene", "threat", "insult", "identity_attack", "sexual_explicit",
}

// optional lists the scores a model may leave out, so that each rule about them is written
// once and not six times.
func (s *Scores) optional() [len(optionalScores)]**float64 {
	return [...]**float64{
		&s.SevereToxicity, &s.Obscene, &s.Threat, &s.Insult, &s.IdentityAttack, &s.SexualExplicit,
	}
}

// AnalyzeResult is what Analyze returns, and AnalyzeSegments for each segment.
type AnalyzeResult struct {
	// Model is the model that produced the scores.
	Model  string `json:"model"`
	Scores Scores `json:"scores"`
}

// clone returns a copy that shares nothing with r: the scores behind pointers are copied
// too, so what a caller does with a result never reaches the cache's.
func (r AnalyzeResult) clone() AnalyzeResult {
	for _, score := range r.Scores.optional() {
		if *score != nil {
			copied := **score
			*score = &copied
		}
	}
	return r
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
	// The model of a call that names none; empty for none, which is the API's default.
	model string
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
	model          string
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

// WithModel sets the model to score with, for every call that does not name one itself (see
// Model): "textdetox", say, which reads many languages, returns only Toxicity, needs a paid
// plan and costs more units. The name is sent as given, so a model newer than this client
// can be named. The default, and "", is none: the API's default model ("original").
func WithModel(name string) Option {
	return func(s *settings) { s.model = name }
}

// An AnalyzeOption changes one call of Analyze, AnalyzeSegments, Submit or SubmitLarge.
type AnalyzeOption func(*analyzeSettings)

type analyzeSettings struct {
	model string
}

// Model names the model to score one call's text with, in place of the client's (see
// WithModel). An empty name names none, and the client's is used.
func Model(name string) AnalyzeOption {
	return func(s *analyzeSettings) { s.model = name }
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

// WithSplitLongTexts sets whether a text longer than the model takes in one request
// (MaxTextLengthOf) is sent as several, cut between sentences where it can be. The default is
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
		model:      s.model,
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
func (c *Client) Analyze(
	ctx context.Context, text string, options ...AnalyzeOption,
) (*AnalyzeResult, error) {
	results, err := c.AnalyzeSegments(ctx, text, options...)
	if err != nil {
		return nil, err
	}
	// The results are this call's own copies, so the first can carry the answer.
	result := &results[0]
	for _, other := range results[1:] {
		result.Scores.Toxicity = max(result.Scores.Toxicity, other.Scores.Toxicity)
		theirs := other.Scores.optional()
		for i, score := range result.Scores.optional() {
			// Only the scores the model has: one it does not return stays nil.
			if *score != nil && *theirs[i] != nil {
				**score = max(**score, **theirs[i])
			}
		}
	}
	return result, nil
}

// AnalyzeSegments scores a text segment by segment: one result for each segment it was sent
// in, in order. It is always a slice, of one result when the text fits in one request (or
// WithSplitLongTexts is off). Segments are sent one after another; the first error is
// returned, with no results, and nothing more is sent. Errors and ctx are as for Analyze.
func (c *Client) AnalyzeSegments(
	ctx context.Context, text string, options ...AnalyzeOption,
) ([]AnalyzeResult, error) {
	if c.configErr != nil {
		return nil, c.configErr
	}
	var call analyzeSettings
	for _, option := range options {
		option(&call)
	}
	model := c.model
	if call.model != "" {
		model = call.model
	}
	segments := []string{text}
	if c.splitLong {
		segments = segmentsOf(text, MaxTextLengthOf(model))
	}
	results := make([]AnalyzeResult, 0, len(segments))
	for _, segment := range segments {
		result, err := c.analyzeOne(ctx, segment, model)
		if err != nil {
			return nil, err
		}
		results = append(results, *result)
	}
	return results, nil
}

// analyzeOne scores one request's worth of text: from the cache, or from the API with
// retries.
func (c *Client) analyzeOne(ctx context.Context, text, model string) (*AnalyzeResult, error) {
	key := ""
	if c.store != nil {
		key = CacheKey(c.baseURL, model, text)
		if cached := c.fromStore(ctx, key); cached != nil {
			return cached, nil
		}
	} else if c.cache != nil {
		key = memoryKey(text, model)
		// A copy of the cached one, so the cache is untouched by whatever the caller does
		// with it.
		if cached, ok := c.cache.get(key); ok {
			cached = cached.clone()
			return &cached, nil
		}
	}
	// No model named is no "model" sent: the request it always was.
	body, err := json.Marshal(struct {
		Text  string `json:"text"`
		Model string `json:"model,omitempty"`
	}{text, model})
	if err != nil {
		return nil, err
	}
	result, err := call(ctx, c,
		apiRequest{method: http.MethodPost, path: "/v1/analyze", body: body, ok: http.StatusOK},
		readResult)
	if err != nil {
		return nil, err
	}
	if c.store != nil {
		c.toStore(ctx, key, result)
	} else if c.cache != nil {
		c.cache.set(key, result.clone())
	}
	return result, nil
}

// memoryKey is the memory cache's key: one model's result for a text is never another's, and
// no model is the default model. The model's length comes first so that no text can be
// mistaken for a model and a text.
func memoryKey(text, model string) string {
	model = modelOrDefault(model)
	return strconv.Itoa(len(model)) + ":" + model + text
}

// apiRequest is one request to the API: what is sent, and the status that is its answer.
type apiRequest struct {
	method string
	path   string
	// nil for a request with no body, which then names no content type either.
	body []byte
	// The one status that is this call's answer. Any other 2xx is not: scores in answer to
	// Submit, or a 202 in answer to Analyze, is an unexpected response.
	ok int
}

// call makes one call to the API: its attempts, the waits between them, and one change of
// publishable key. It is a function because a method cannot have a type parameter.
func call[T any](
	ctx context.Context, c *Client, request apiRequest, read func([]byte) *T,
) (*T, error) {
	address := c.baseURL + request.path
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
			proof, err = c.deviceKey.proof(request.method, address, credential, c.now())
			if err != nil {
				return nil, fmt.Errorf("detoxify: signing the request with the device key: %w", err)
			}
		}

		result, failure, retryable := attempt(ctx, c, address, request, credential, proof, read)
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
	ctx context.Context, c *Client, address string, sending apiRequest, credential, proof string,
	read func([]byte) *T,
) (*T, *Error, bool) {
	// The timeout covers reading the body too, so a server that sends headers and then stalls
	// is still cut off.
	attemptCtx, cancel := context.WithTimeout(ctx, c.timeout)
	defer cancel()

	// A nil reader, not a reader of nothing: only then is no body sent at all.
	var body io.Reader
	if sending.body != nil {
		body = bytes.NewReader(sending.body)
	}
	request, err := http.NewRequestWithContext(attemptCtx, sending.method, address, body)
	if err != nil {
		// A base URL that cannot be parsed is the caller's mistake and fails the same way
		// every time.
		return nil, &Error{Message: "The base URL is not valid.", cause: err}, false
	}
	request.Header.Set("Accept", "application/json")
	if sending.body != nil {
		request.Header.Set("Content-Type", "application/json")
	}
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

	if status == sending.ok {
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
// promises: a model, and toxicity as a number. It has whichever of the other scores the
// answer sent as numbers, whatever the model. Fields it does not know are ignored.
func readResult(raw []byte) *AnalyzeResult {
	// The scores are read loosely, so that one sent as something other than a number is
	// left out rather than failing the whole answer.
	var decoded struct {
		Model  *string        `json:"model"`
		Scores map[string]any `json:"scores"`
	}
	if json.Unmarshal(raw, &decoded) != nil || decoded.Model == nil || decoded.Scores == nil {
		return nil
	}
	toxicity, given := decoded.Scores["toxicity"].(float64)
	if !given {
		return nil
	}
	result := &AnalyzeResult{Model: *decoded.Model, Scores: Scores{Toxicity: toxicity}}
	for i, score := range result.Scores.optional() {
		if value, given := decoded.Scores[optionalScores[i]].(float64); given {
			*score = &value
		}
	}
	return result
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
