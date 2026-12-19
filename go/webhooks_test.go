package detoxify

import (
	"encoding/json"
	"net/http"
	"os"
	"reflect"
	"strconv"
	"strings"
	"testing"
	"time"
)

// webhooksFile is conformance/webhooks.json: what every client must do with no request, a
// result's id and checking a delivery. This client is checked against every vector in it.
type webhooksFile struct {
	Whitespace []rune `json:"whitespace"`
	ResultIDs  []struct {
		Name  string `json:"name"`
		Text  string `json:"text"`
		Model string `json:"model"` // null, for no model, is ""
		ID    string `json:"id"`
	} `json:"resultIds"`
	Signatures []struct {
		Secret    string `json:"secret"`
		ID        string `json:"id"`
		Timestamp int64  `json:"timestamp"`
		Body      string `json:"body"`
		Signature string `json:"signature"`
	} `json:"signatures"`
	Verifications []verification `json:"verifications"`
}

type verification struct {
	Name             string            `json:"name"`
	Secret           string            `json:"secret"`
	Headers          map[string]string `json:"headers"`
	Body             string            `json:"body"`
	Now              int64             `json:"now"`
	ToleranceSeconds *int              `json:"toleranceSeconds"`
	Valid            bool              `json:"valid"`
	// The event as the file spells it, which is not as the API does: resultId.
	Event *struct {
		ID          string         `json:"id"`
		Type        string         `json:"type"`
		Created     string         `json:"created"`
		Environment string         `json:"environment"`
		ResultID    string         `json:"resultId"`
		Result      *AnalyzeResult `json:"result"`
		Error       *ResultError   `json:"error"`
	} `json:"event"`
}

// options are the vector's: its time, and its tolerance when it has one.
func (v verification) options() []VerifyOption {
	options := []VerifyOption{at(v.Now)}
	if v.ToleranceSeconds != nil {
		options = append(options, WebhookTolerance(time.Duration(*v.ToleranceSeconds)*time.Second))
	}
	return options
}

func at(seconds int64) VerifyOption {
	return webhookNow(func() time.Time { return time.Unix(seconds, 0) })
}

func readWebhooksFile(t *testing.T) webhooksFile {
	t.Helper()
	raw, err := os.ReadFile("../conformance/webhooks.json")
	if err != nil {
		t.Fatal(err)
	}
	var file webhooksFile
	if err := json.Unmarshal(raw, &file); err != nil {
		t.Fatal(err)
	}
	if len(file.ResultIDs) == 0 || len(file.Signatures) == 0 || len(file.Verifications) == 0 ||
		len(file.Whitespace) == 0 {
		t.Fatal("webhooks.json has no whitespace, result ids, signatures or verifications")
	}
	return file
}

func TestTheWhitespaceListIsTheSharedOne(t *testing.T) {
	listed := map[rune]bool{}
	for _, r := range readWebhooksFile(t).Whitespace {
		listed[r] = true
	}
	for r := rune(0); r <= 0x10FFFF; r++ {
		if isWhitespace(r) != listed[r] {
			t.Errorf("U+%04X: whitespace here is %v, and in the file %v", r, isWhitespace(r), listed[r])
		}
	}
}

func TestResultIDsAreTheSharedOnes(t *testing.T) {
	for _, vector := range readWebhooksFile(t).ResultIDs {
		t.Run(vector.Name, func(t *testing.T) {
			if got := ResultID(vector.Text, vector.Model); got != vector.ID {
				t.Errorf("ResultID(%q, %q) is %s, want %s", vector.Text, vector.Model, got, vector.ID)
			}
		})
	}
}

func TestAResultIDKeepsBytesThatAreNotUTF8(t *testing.T) {
	// Cleaning looks only for whitespace: what it does not understand it leaves alone.
	if ResultID("a\xff b", "") == ResultID("a� b", "") {
		t.Error("a byte that is not UTF-8 was made into U+FFFD")
	}
	if ResultID(" a\xff  b ", "") != ResultID("a\xff b", "") {
		t.Error("a text with such a byte was not cleaned around it")
	}
}

func TestVerificationsAreTheSharedOnes(t *testing.T) {
	for _, vector := range readWebhooksFile(t).Verifications {
		t.Run(vector.Name, func(t *testing.T) {
			event, err := VerifyWebhook(vector.Secret, vector.Headers, vector.Body, vector.options()...)

			if vector.Valid {
				if err != nil {
					t.Fatalf("error %v, want the event", err)
				}
				want := WebhookEvent{
					ID: vector.Event.ID, Type: vector.Event.Type, Created: vector.Event.Created,
					Environment: vector.Event.Environment, ResultID: vector.Event.ResultID,
					Result: vector.Event.Result, Error: vector.Event.Error,
				}
				if !reflect.DeepEqual(event, want) {
					t.Errorf("event %+v, want %+v", event, want)
				}
				return
			}

			// A plain *Error: not a kind, and for want of a status least of all a network error.
			failure, plain := err.(*Error)
			if !plain || failure.Code != "invalid_webhook" || failure.Status != 0 {
				t.Fatalf("error %#v, want an *Error of code invalid_webhook and no status", err)
			}
			// Nothing an attacker could use, or a log should not hold.
			for _, form := range []string{failure.Message, err.Error()} {
				if strings.Contains(form, vector.Secret) {
					t.Errorf("the error holds the secret: %s", form)
				}
			}
			if !reflect.DeepEqual(event, WebhookEvent{}) {
				t.Errorf("an event beside the error: %+v", event)
			}
		})
	}
}

func TestADeliveryIsCheckedWhicheverWayItsBodyAndHeadersAreHeld(t *testing.T) {
	vector := readWebhooksFile(t).Verifications[0]
	want, err := VerifyWebhook(vector.Secret, vector.Headers, vector.Body, at(vector.Now))
	if err != nil {
		t.Fatal(err)
	}
	check := func(name string, event WebhookEvent, err error) {
		t.Helper()
		if err != nil || !reflect.DeepEqual(event, want) {
			t.Errorf("%s: event %+v (error %v), want %+v", name, event, err, want)
		}
	}

	// The body as bytes, as io.ReadAll hands a request's over.
	event, err := VerifyWebhook(vector.Secret, vector.Headers, []byte(vector.Body), at(vector.Now))
	check("bytes", event, err)
	event, err = VerifyWebhook(vector.Secret, vector.Headers, json.RawMessage(vector.Body), at(vector.Now))
	check("json.RawMessage", event, err)

	// Headers as net/http holds them: canonical names, a list for each.
	canonical := http.Header{}
	lists := map[string][]string{}
	byHand := http.Header{}
	for name, value := range vector.Headers {
		canonical.Set(name, value)
		lists[strings.ToUpper(name)] = []string{value, "another"}
		byHand[name] = []string{value}
	}
	event, err = VerifyWebhook(vector.Secret, canonical, []byte(vector.Body), at(vector.Now))
	check("http.Header", event, err)
	event, err = VerifyWebhook(vector.Secret, lists, vector.Body, at(vector.Now))
	check("map[string][]string", event, err)
	event, err = VerifyWebhook(vector.Secret, byHand, vector.Body, at(vector.Now))
	check("an http.Header made by hand", event, err)

	// A header with no value at all is a header that is missing.
	canonical["Webhook-Id"] = nil
	if _, err := VerifyWebhook(vector.Secret, canonical, vector.Body, at(vector.Now)); err == nil ||
		!strings.Contains(err.Error(), "missing") {
		t.Errorf("error %v, want a header missing", err)
	}
}

func TestTheClockIsUsedWhenNotToldTheTimeSoAnOldDeliveryIsRefused(t *testing.T) {
	vector := readWebhooksFile(t).Verifications[0]

	_, err := VerifyWebhook(vector.Secret, vector.Headers, vector.Body)

	failure, plain := err.(*Error)
	if !plain || failure.Code != "invalid_webhook" || !strings.Contains(failure.Message, "timestamp") {
		t.Errorf("error %v, want invalid_webhook for the timestamp", err)
	}
}

func TestNothingIsCheckedWithoutASecret(t *testing.T) {
	vector := readWebhooksFile(t).Verifications[0]

	_, err := VerifyWebhook("", vector.Headers, vector.Body, at(vector.Now))

	if failure, plain := err.(*Error); !plain || failure.Code != "invalid_configuration" {
		t.Errorf("error %v, want invalid_configuration", err)
	}
}

func TestSignaturesAreTheSharedOnes(t *testing.T) {
	for index, vector := range readWebhooksFile(t).Signatures {
		t.Run(strconv.Itoa(index), func(t *testing.T) {
			headers := map[string]string{
				"webhook-id":        vector.ID,
				"webhook-timestamp": strconv.FormatInt(vector.Timestamp, 10),
				"webhook-signature": vector.Signature,
			}
			// Genuine: whether it is also an event is the body's affair.
			_, err := VerifyWebhook(vector.Secret, headers, vector.Body, at(vector.Timestamp))
			if err != nil && !strings.Contains(err.Error(), "is not an event") {
				t.Errorf("error %v, want the signature taken as genuine", err)
			}

			// And no other signature is: one character of it changed.
			last := vector.Signature[len(vector.Signature)-1]
			changed := vector.Signature[:len(vector.Signature)-1] + string(rune(last^1))
			headers["webhook-signature"] = changed
			_, err = VerifyWebhook(vector.Secret, headers, vector.Body, at(vector.Timestamp))
			if err == nil || !strings.Contains(err.Error(), "does not match") {
				t.Errorf("error %v for a changed signature, want it refused", err)
			}
		})
	}
}

func TestATimestampTooLargeToBeATimeIsRefused(t *testing.T) {
	vector := readWebhooksFile(t).Verifications[0]
	headers := map[string]string{}
	for name, value := range vector.Headers {
		headers[name] = value
	}
	headers["webhook-timestamp"] = strings.Repeat("9", 40)

	_, err := VerifyWebhook(vector.Secret, headers, vector.Body, at(vector.Now))

	if failure, plain := err.(*Error); !plain || failure.Code != "invalid_webhook" {
		t.Errorf("error %v, want invalid_webhook", err)
	}
}
