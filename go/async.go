package detoxify

import (
	"context"
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// What Status is, on a Submission and an AsyncResult.
const (
	// StatusPending: the text has been taken and is not scored yet.
	StatusPending = "pending"
	// StatusCompleted: the text was scored, and Result has the scores.
	StatusCompleted = "completed"
	// StatusFailed: the text could not be scored, and Error says why.
	StatusFailed = "failed"
)

// DefaultWaitTimeout is how long WaitForResult waits for a result unless told otherwise.
const DefaultWaitTimeout = 60 * time.Second

// The waits between WaitForResult's asks: half a second, doubling, never over five.
const (
	firstWait   = 500 * time.Millisecond
	longestWait = 5 * time.Second
)

// Submission is what Submit answers with: where the result will be.
type Submission struct {
	// ID is the result's id: what GetResult takes, and what a webhook's delivery names.
	ID string `json:"id"`
	// Status is always StatusPending: the text has been taken, not scored.
	Status string `json:"status"`
	// Environment is the environment the call named.
	Environment string `json:"environment"`
}

// ResultError is why an asynchronous call could not be scored: one of the API's error codes,
// and its meaning. It is a description, not a Go error: a failed result is returned, not
// raised.
type ResultError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

// AsyncResult is the result of an asynchronous call, as GetResult finds it: not scored yet,
// scored, or failed. Tell them apart by Status.
type AsyncResult struct {
	// ID is the result's id.
	ID string `json:"id"`
	// Status is StatusPending, StatusCompleted or StatusFailed.
	Status string `json:"status"`
	// Result is what Analyze would have answered, when Status is StatusCompleted; nil
	// otherwise.
	Result *AnalyzeResult `json:"result,omitempty"`
	// Error is why it could not be scored, when Status is StatusFailed; nil otherwise.
	Error *ResultError `json:"error,omitempty"`
}

// A WaitOption changes one call of WaitForResult.
type WaitOption func(*waitSettings)

type waitSettings struct {
	timeout time.Duration
}

// WaitTimeout sets how long the waits between WaitForResult's asks may add up to. The default
// is DefaultWaitTimeout, 60 seconds. To bound the whole call by the clock, requests included,
// give WaitForResult a context with a deadline.
func WaitTimeout(timeout time.Duration) WaitOption {
	return func(s *waitSettings) { s.timeout = timeout }
}

// Submit hands a text over to be scored later, in server mode, and returns at once with the
// id its result will have. When it is scored, the webhooks of environment (one of your
// account's environments: "production", say) are each sent the result (check a delivery with
// VerifyWebhook); GetResult and WaitForResult fetch it by the id. It needs a paid plan, and
// costs what Analyze costs, once it is scored. Model names the model, as for Analyze.
//
// The text is sent whole: one longer than the model takes is refused by the API
// (*InvalidRequestError). Use SubmitLarge for those. Nothing is read from or kept in the
// cache. It is retried like Analyze, and errors and ctx are as for Analyze.
func (c *Client) Submit(
	ctx context.Context, text, environment string, options ...AnalyzeOption,
) (Submission, error) {
	model, err := c.submitting(environment, options)
	if err != nil {
		return Submission{}, err
	}
	return c.submitOne(ctx, text, environment, model)
}

// SubmitLarge is Submit for a text of any length: a text longer than the model takes is sent
// in segments, cut as Analyze cuts it (whatever WithSplitLongTexts says), and each segment is
// a submission of its own, with its own id and its own delivery. One submission for each
// segment, in order; always a slice.
//
// Segments are sent one after another. The first error is returned, with no submissions, and
// nothing more is sent, but the segments already taken stay taken: they are scored, charged
// and delivered.
func (c *Client) SubmitLarge(
	ctx context.Context, text, environment string, options ...AnalyzeOption,
) ([]Submission, error) {
	model, err := c.submitting(environment, options)
	if err != nil {
		return nil, err
	}
	segments := segmentsOf(text, MaxTextLengthOf(model))
	submissions := make([]Submission, 0, len(segments))
	for _, segment := range segments {
		submission, err := c.submitOne(ctx, segment, environment, model)
		if err != nil {
			return nil, err
		}
		submissions = append(submissions, submission)
	}
	return submissions, nil
}

// GetResult returns, in server mode, the result of an asynchronous call, by the id Submit
// answered with: StatusPending, StatusCompleted with the scores, or StatusFailed with why. A
// failed result is returned, not an error. An id that is not yours, or is no longer kept
// (three days after your last call for it), is an *Error with the code "not_found". It is
// free, retried like Analyze and never cached. Errors and ctx are as for Analyze.
func (c *Client) GetResult(ctx context.Context, id string) (AsyncResult, error) {
	if err := c.serverOnly("fetch a result"); err != nil {
		return AsyncResult{}, err
	}
	if id == "" {
		return AsyncResult{}, configurationError("GetResult takes the result's id, and was given none.")
	}
	result, err := call(ctx, c,
		apiRequest{method: http.MethodGet, path: "/v1/results/" + pathSegment(id), ok: http.StatusOK},
		readAsyncResult)
	if err != nil {
		return AsyncResult{}, err
	}
	return *result, nil
}

// WaitForResult asks for a result, in server mode, until it is no longer pending, and returns
// it: StatusCompleted or StatusFailed. It asks at once, then after half a second, then after
// twice as long each time up to five seconds. If the waits would add up to more than the
// timeout (see WaitTimeout), the error is an *Error with the code "wait_timeout": the result
// may still come, so ask again later or rely on your webhook.
//
// Whatever GetResult returns as an error ends the wait, unchanged. Cancelling ctx ends it
// too, and the error is then ctx.Err().
func (c *Client) WaitForResult(
	ctx context.Context, id string, options ...WaitOption,
) (AsyncResult, error) {
	settings := waitSettings{timeout: DefaultWaitTimeout}
	for _, option := range options {
		option(&settings)
	}
	waited := time.Duration(0)
	for wait := firstWait; ; wait = min(wait*2, longestWait) {
		result, err := c.GetResult(ctx, id)
		if err != nil {
			return AsyncResult{}, err
		}
		if result.Status != StatusPending {
			return result, nil
		}
		if waited+wait > settings.timeout {
			// A plain *Error, like a mistake in the setup: no response is missing, so it must
			// not go through errorFor, which would take it for a network problem.
			return AsyncResult{}, &Error{
				Code: "wait_timeout",
				Message: "The result was still pending after " +
					strconv.FormatFloat(waited.Seconds(), 'f', -1, 64) + " seconds of waiting.",
			}
		}
		if err := c.sleep(ctx, wait); err != nil {
			return AsyncResult{}, err
		}
		// A sleep of one's own may not watch the context; the wait ends with it all the same.
		if err := ctx.Err(); err != nil {
			return AsyncResult{}, err
		}
		waited += wait
	}
}

// submitting is what Submit and SubmitLarge check before sending anything. It returns the
// model in force: the call's, else the client's, else none.
func (c *Client) submitting(environment string, options []AnalyzeOption) (string, error) {
	if err := c.serverOnly("make an asynchronous call"); err != nil {
		return "", err
	}
	if environment == "" {
		return "", configurationError(
			`Submit takes the environment whose webhooks get the result ("production", say), ` +
				"and was given none.")
	}
	var call analyzeSettings
	for _, option := range options {
		option(&call)
	}
	if call.model != "" {
		return call.model, nil
	}
	return c.model, nil
}

// submitOne hands over one request's worth of text.
func (c *Client) submitOne(
	ctx context.Context, text, environment, model string,
) (Submission, error) {
	// Analyze's request with the environment added; no model named is no "model" sent.
	body, err := json.Marshal(struct {
		Text        string `json:"text"`
		Model       string `json:"model,omitempty"`
		Environment string `json:"environment"`
	}{text, model, environment})
	if err != nil {
		return Submission{}, err
	}
	// Taken, to be answered later. Scores at once (a 200) are not what was asked for.
	submission, err := call(ctx, c,
		apiRequest{method: http.MethodPost, path: "/v1/analyze", body: body, ok: http.StatusAccepted},
		readSubmission)
	if err != nil {
		return Submission{}, err
	}
	return *submission, nil
}

// serverOnly returns why this client cannot make an asynchronous call or fetch its result,
// or nil. They are a server's: the API refuses a publishable key for them, so a client in
// client mode says so before sending anything.
func (c *Client) serverOnly(what string) error {
	switch {
	case c.configErr != nil:
		return c.configErr
	case c.mode != ModeServer:
		return configurationError(
			"A client in client mode cannot " + what + ": do it on your server, with your API key.")
	}
	return nil
}

// pathSegment is an id as one segment of a path, whatever it holds: every byte but letters,
// digits and "-._~" percent-encoded, so no id can name another path. It is written out
// because url.PathEscape leaves more than those as they are.
func pathSegment(id string) string {
	const hex = "0123456789ABCDEF"
	var out strings.Builder
	for i := 0; i < len(id); i++ {
		b := id[i]
		switch {
		case 'A' <= b && b <= 'Z', 'a' <= b && b <= 'z', '0' <= b && b <= '9',
			b == '-', b == '.', b == '_', b == '~':
			out.WriteByte(b)
		default:
			out.WriteByte('%')
			out.WriteByte(hex[b>>4])
			out.WriteByte(hex[b&0xF])
		}
	}
	return out.String()
}

// readSubmission decodes a 202's body, or returns nil if it lacks any of the three strings
// the contract promises.
func readSubmission(raw []byte) *Submission {
	var decoded struct {
		ID          *string `json:"id"`
		Status      *string `json:"status"`
		Environment *string `json:"environment"`
	}
	if json.Unmarshal(raw, &decoded) != nil || decoded.ID == nil || decoded.Status == nil ||
		decoded.Environment == nil {
		return nil
	}
	return &Submission{ID: *decoded.ID, Status: *decoded.Status, Environment: *decoded.Environment}
}

// readAsyncResult decodes a result's 200, or returns nil if it is not one: no id, a status
// that is none of the three, a completed one whose result is not a result, or a failed one
// that does not say why.
func readAsyncResult(raw []byte) *AsyncResult {
	var decoded struct {
		ID     *string         `json:"id"`
		Status any             `json:"status"`
		Result json.RawMessage `json:"result"`
		Error  json.RawMessage `json:"error"`
	}
	if json.Unmarshal(raw, &decoded) != nil || decoded.ID == nil {
		return nil
	}
	switch decoded.Status {
	case StatusPending:
		return &AsyncResult{ID: *decoded.ID, Status: StatusPending}
	case StatusCompleted:
		if result := readResult(decoded.Result); result != nil {
			return &AsyncResult{ID: *decoded.ID, Status: StatusCompleted, Result: result}
		}
	case StatusFailed:
		if failure := readResultError(decoded.Error); failure != nil {
			return &AsyncResult{ID: *decoded.ID, Status: StatusFailed, Error: failure}
		}
	}
	return nil
}

// readResultError decodes why a call failed, { code, message }, or returns nil if either is
// not a string.
func readResultError(raw []byte) *ResultError {
	var decoded struct {
		Code    *string `json:"code"`
		Message *string `json:"message"`
	}
	if json.Unmarshal(raw, &decoded) != nil || decoded.Code == nil || decoded.Message == nil {
		return nil
	}
	return &ResultError{Code: *decoded.Code, Message: *decoded.Message}
}
