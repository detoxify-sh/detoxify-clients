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
// Results are cached in memory (see WithCache); errors never are. A Client is safe for
// concurrent use; keep one and reuse it.
//
// A text longer than one request takes (MaxTextLength) is sent in segments (see
// WithSplitLongTexts and AnalyzeSegments).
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
	baseURL    string
	apiKey     string
	timeout    time.Duration
	maxRetries int
	splitLong  bool
	httpClient *http.Client
	userAgent  string
	cache      *lru[string, AnalyzeResult] // nil: off
	sleep      func(context.Context, time.Duration) error
	now        func() time.Time
}

// An Option configures a Client.
type Option func(*settings)

type settings struct {
	apiKey     *string
	baseURL    string
	timeout    time.Duration
	maxRetries int
	splitLong  bool
	cache      *CacheOptions
	httpClient *http.Client
	sleep      func(context.Context, time.Duration) error
	now        func() time.Time
}

// WithAPIKey sets the API key (dtx_…). Without this option the key is read from the
// DETOXIFY_API_KEY environment variable. An empty key calls without one, whatever the
// environment holds; calls without a key get the small anonymous allowance.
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
// WithCache(nil), or a MaxSize of 0, turns it off.
func WithCache(cache *CacheOptions) Option {
	return func(s *settings) {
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
// timeout that is not positive, a negative cache size), as those are mistakes in the code
// calling it rather than conditions to handle.
func New(options ...Option) *Client {
	s := settings{
		baseURL:    DefaultBaseURL,
		timeout:    DefaultTimeout,
		maxRetries: DefaultMaxRetries,
		splitLong:  true,
		cache:      &CacheOptions{MaxSize: DefaultCacheMaxSize},
		httpClient: http.DefaultClient,
		sleep:      sleepFor,
		now:        time.Now,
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
	if s.httpClient == nil {
		s.httpClient = http.DefaultClient
	}

	apiKey := os.Getenv("DETOXIFY_API_KEY")
	if s.apiKey != nil {
		apiKey = *s.apiKey
	}
	client := &Client{
		baseURL:    strings.TrimRight(s.baseURL, "/"),
		apiKey:     apiKey,
		timeout:    s.timeout,
		maxRetries: s.maxRetries,
		splitLong:  s.splitLong,
		httpClient: s.httpClient,
		userAgent: fmt.Sprintf("detoxify-sh-go/%s (go/%s)",
			Version, strings.TrimPrefix(runtime.Version(), "go")),
		sleep: s.sleep,
		now:   s.now,
	}
	if s.cache.MaxSize > 0 {
		maxAge := s.cache.MaxAge
		if maxAge == 0 {
			maxAge = DefaultCacheMaxAge
		}
		client.cache = newLRU[string, AnalyzeResult](s.cache.MaxSize, maxAge, s.now)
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
	if c.cache != nil {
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

	for retry := 0; ; retry++ {
		result, failure, retryable := c.attempt(ctx, body)
		if result != nil {
			if c.cache != nil {
				c.cache.set(text, *result)
			}
			return result, nil
		}
		if ctx.Err() != nil {
			return nil, ctx.Err()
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
	}
}

// attempt makes one request. It returns the result, or the error and whether a retry may
// succeed.
func (c *Client) attempt(ctx context.Context, body []byte) (*AnalyzeResult, *Error, bool) {
	// The timeout covers reading the body too, so a server that sends headers and then stalls
	// is still cut off.
	attemptCtx, cancel := context.WithTimeout(ctx, c.timeout)
	defer cancel()

	request, err := http.NewRequestWithContext(
		attemptCtx, http.MethodPost, c.baseURL+"/v1/analyze", bytes.NewReader(body))
	if err != nil {
		// A base URL that cannot be parsed is the caller's mistake and fails the same way
		// every time.
		return nil, &Error{Message: "The base URL is not valid.", cause: err}, false
	}
	request.Header.Set("Accept", "application/json")
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("User-Agent", c.userAgent)
	if c.apiKey != "" {
		request.Header.Set("Authorization", "Bearer "+c.apiKey)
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
		if result := readResult(raw); result != nil {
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
