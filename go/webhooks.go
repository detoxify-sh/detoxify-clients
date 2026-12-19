package detoxify

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

/*
 * What an asynchronous call needs that is not a request: the id a text's result has, and
 * checking that a webhook delivery is genuine. Neither needs a client, a key or a mode, so
 * both are plain functions.
 */

// WebhookEvent is what a delivery says happened: a result is ready, or the call could not be
// scored.
type WebhookEvent struct {
	// ID is this delivery's id, the same on every retry: drop one you have already handled.
	ID string `json:"id"`
	// Type is EventCompleted or EventFailed; or a type newer than this client, as sent.
	Type string `json:"type"`
	// Created is when the result was ready, in ISO 8601 (time.RFC3339 parses it).
	Created string `json:"created"`
	// Environment is the environment the call named.
	Environment string `json:"environment"`
	// ResultID is the id the call was answered with (Submission.ID).
	ResultID string `json:"result_id"`
	// Result is the scores, on EventCompleted: what Analyze would have answered. Nil
	// otherwise.
	Result *AnalyzeResult `json:"result,omitempty"`
	// Error is why, on EventFailed. Nil otherwise.
	Error *ResultError `json:"error,omitempty"`
}

// What a WebhookEvent's Type is.
const (
	// EventCompleted: the text was scored, and the event's Result has the scores.
	EventCompleted = "analysis.completed"
	// EventFailed: the text could not be scored, and the event's Error says why.
	EventFailed = "analysis.failed"
)

// DefaultWebhookTolerance is how far a delivery's timestamp may be from now unless told
// otherwise.
const DefaultWebhookTolerance = 300 * time.Second

// isWhitespace reports whether the API treats a code point as whitespace when it cleans a
// text. The list is written out, and not left to unicode.IsSpace or strings.TrimSpace, so
// that it is the same list every client carries: theirs has U+0085 and lacks U+FEFF.
func isWhitespace(r rune) bool {
	switch r {
	case 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680,
		0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200A,
		0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF:
		return true
	}
	return false
}

// cleaned is a text as the API cleans it before it measures, scores or names it: no
// whitespace at either end, and each run of whitespace inside as one space.
func cleaned(text string) string {
	var out strings.Builder
	pending := false
	for i := 0; i < len(text); {
		r, size := utf8.DecodeRuneInString(text[i:])
		if isWhitespace(r) {
			pending = out.Len() > 0
			i += size
			continue
		}
		if pending {
			out.WriteByte(' ')
			pending = false
		}
		// The bytes as they are, so that one that is not UTF-8 is not made into another.
		out.WriteString(text[i : i+size])
		i += size
	}
	return out.String()
}

// ResultID returns the id the result of scoring text with model has: what Submit answers
// with for them, computed here without a request. With it you can tell which text a
// webhook's delivery is about without keeping the ids you were given.
//
// It is the SHA-256, in hex, of the model's name, a zero byte and the text as the API cleans
// it. An empty model is the default model ("original"); any other name is used as given.
func ResultID(text, model string) string {
	sum := sha256.Sum256([]byte(modelOrDefault(model) + "\x00" + cleaned(text)))
	return hex.EncodeToString(sum[:])
}

// A VerifyOption changes one call of VerifyWebhook.
type VerifyOption func(*verifySettings)

type verifySettings struct {
	tolerance time.Duration
	now       func() time.Time
}

// WebhookTolerance sets how far a delivery's timestamp may be from now, before or after. The
// default is DefaultWebhookTolerance, five minutes.
func WebhookTolerance(tolerance time.Duration) VerifyOption {
	return func(s *verifySettings) { s.tolerance = tolerance }
}

// webhookNow replaces the clock a delivery's age is measured by. For tests.
func webhookNow(now func() time.Time) VerifyOption {
	return func(s *verifySettings) { s.now = now }
}

// invalidWebhook is a delivery that failed a check. Like a mistake in the setup it is a plain
// *Error with no status, and never goes through errorFor. Its message says which check, and
// must never hold the secret or the signature expected.
func invalidWebhook(problem string) *Error {
	return &Error{
		Code:    "invalid_webhook",
		Message: "This is not a genuine webhook delivery: " + problem + ".",
	}
}

// VerifyWebhook checks that a request to your webhook came from us, and returns what it
// says.
//
// secret is the webhook's secret (whsec_…), as the console showed it. headers are the
// request's: an http.Header (r.Header), or a map of your own making, whatever the case of
// its names. body is the request's body exactly as it arrived, before any JSON parsing, as
// bytes or a string: a body parsed and written out again is not the body that was signed.
//
// The error is an *Error with the code "invalid_webhook" if the signature is not ours, the
// delivery is older than the tolerance (someone sending an old one again; see
// WebhookTolerance), or the body is not an event. Answer those with a 400, and anything this
// returns with a 2xx. Its message says which check failed and never holds the secret.
func VerifyWebhook[
	Headers http.Header | map[string][]string | map[string]string,
	Body ~string | ~[]byte,
](secret string, headers Headers, body Body, options ...VerifyOption) (WebhookEvent, error) {
	settings := verifySettings{tolerance: DefaultWebhookTolerance, now: time.Now}
	for _, option := range options {
		option(&settings)
	}
	if secret == "" {
		return WebhookEvent{}, configurationError("VerifyWebhook needs the webhook's secret (whsec_…).")
	}
	event, failure := verifyWebhook(secret, headerLookup(headers), []byte(body), settings)
	if failure != nil {
		return WebhookEvent{}, failure
	}
	return *event, nil
}

// headerLookup returns how to read one header, by its lower-case name, from any of the
// forms VerifyWebhook takes. Names are matched whatever their case: an http.Header built by
// net/http has them in its canonical form, and a map built by hand in any.
func headerLookup(headers any) func(name string) (string, bool) {
	var lists map[string][]string
	switch headers := headers.(type) {
	case http.Header:
		lists = headers
	case map[string][]string:
		lists = headers
	case map[string]string:
		return func(name string) (string, bool) { return headerNamed(headers, name, oneValue) }
	}
	return func(name string) (string, bool) { return headerNamed(lists, name, firstValue) }
}

func oneValue(value string) (string, bool) { return value, true }

func firstValue(values []string) (string, bool) {
	if len(values) == 0 {
		return "", false
	}
	return values[0], true
}

// headerNamed finds a header whatever the case of its name. Where a map made by hand holds
// the name twice, in two cases, the one that sorts first is taken, so the answer does not
// depend on the order a map happens to be read in.
func headerNamed[V any](
	headers map[string]V, name string, read func(V) (string, bool),
) (string, bool) {
	found, value := "", ""
	for given, values := range headers {
		if !strings.EqualFold(given, name) {
			continue
		}
		if one, ok := read(values); ok && (found == "" || given < found) {
			found, value = given, one
		}
	}
	return value, found != ""
}

func verifyWebhook(
	secret string, header func(string) (string, bool), body []byte, settings verifySettings,
) (*WebhookEvent, *Error) {
	id, hasID := header("webhook-id")
	timestamp, hasTimestamp := header("webhook-timestamp")
	signature, hasSignature := header("webhook-signature")
	if !hasID || !hasTimestamp || !hasSignature {
		return nil, invalidWebhook("a webhook-id, webhook-timestamp or webhook-signature header is missing")
	}

	if timestamp == "" || strings.Trim(timestamp, "0123456789") != "" {
		return nil, invalidWebhook("its timestamp is not a whole number")
	}
	// Digits only, so the one way left to fail is a number too large to be a time at all.
	sent, err := strconv.ParseInt(timestamp, 10, 64)
	if err != nil {
		return nil, invalidWebhook("its timestamp is too far from now")
	}
	// Neither can be negative enough, nor sent negative at all, for this to overflow.
	apart := settings.now().Unix() - sent
	if apart < 0 {
		apart = -apart
	}
	if float64(apart) > settings.tolerance.Seconds() {
		return nil, invalidWebhook("its timestamp is too far from now")
	}

	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(id + "." + timestamp + "."))
	mac.Write(body)
	expected := []byte("v1=" + hex.EncodeToString(mac.Sum(nil)))

	// Every entry is compared, and each in constant time, so the time taken says nothing of
	// which entry matched or where one differed.
	genuine, versioned := false, false
	for _, entry := range strings.Split(signature, " ") {
		if !strings.HasPrefix(entry, "v1=") {
			continue
		}
		versioned = true
		if hmac.Equal([]byte(entry), expected) {
			genuine = true
		}
	}
	if !versioned {
		return nil, invalidWebhook("its signature header has no v1 signature")
	}
	if !genuine {
		return nil, invalidWebhook("its signature does not match")
	}

	event := readEvent(body)
	if event == nil {
		return nil, invalidWebhook("its body is not an event")
	}
	return event, nil
}

// readEvent decodes a delivery's body, or returns nil if it is not an event: a JSON object
// with the five strings every event has. Its result is read by the rule every result is read
// by, and is nil when there is none that passes it; its error likewise.
func readEvent(raw []byte) *WebhookEvent {
	var decoded struct {
		ID          *string         `json:"id"`
		Type        *string         `json:"type"`
		Created     *string         `json:"created"`
		Environment *string         `json:"environment"`
		ResultID    *string         `json:"result_id"`
		Result      json.RawMessage `json:"result"`
		Error       json.RawMessage `json:"error"`
	}
	if json.Unmarshal(raw, &decoded) != nil || decoded.ID == nil || decoded.Type == nil ||
		decoded.Created == nil || decoded.Environment == nil || decoded.ResultID == nil {
		return nil
	}
	return &WebhookEvent{
		ID:          *decoded.ID,
		Type:        *decoded.Type,
		Created:     *decoded.Created,
		Environment: *decoded.Environment,
		ResultID:    *decoded.ResultID,
		Result:      readResult(decoded.Result),
		Error:       readResultError(decoded.Error),
	}
}
