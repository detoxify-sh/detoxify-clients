package detoxify

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net"
	"net/http"
	"os"
	"reflect"
	"regexp"
	"strings"
	"testing"
	"time"
	"unicode/utf16"
)

/*
 * Plays every case in conformance/cases.json against this client. The rules for a runner are
 * at the top of that file. The server is the shared one, started by hand with
 * `node conformance/server.mjs`; without DETOXIFY_CONFORMANCE_URL these tests skip, so
 * `go test` works with no Node installed.
 */

type conformanceFile struct {
	APIKey         string            `json:"apiKey"`
	UserAgent      string            `json:"userAgent"`
	MaxTextLength  int               `json:"maxTextLength"`
	MaxTextLengths map[string]int    `json:"maxTextLengths"`
	Cases          []conformanceCase `json:"cases"`
}

type conformanceCase struct {
	Name    string            `json:"name"`
	Connect string            `json:"connect"`
	Env     map[string]string `json:"env"`
	// What the case needs of a client beyond the common surface. This client has all of it.
	Requires []string `json:"requires"`
	Client   struct {
		APIKey          *string  `json:"apiKey"`
		MaxRetries      *int     `json:"maxRetries"`
		TimeoutMs       *int     `json:"timeoutMs"`
		SplitLongTexts  *bool    `json:"splitLongTexts"`
		Mode            *string  `json:"mode"`
		PublishableKey  *string  `json:"publishableKey"`
		PublishableKeys []string `json:"publishableKeys"`
		DeviceKey       bool     `json:"deviceKey"`
		Model           string   `json:"model"`
	} `json:"client"`
	// Options of the one call.
	Call struct {
		Model string `json:"model"`
	} `json:"call"`
	Method string `json:"method"`
	// For submit and submitLarge.
	Environment string `json:"environment"`
	// For getResult and waitForResult.
	ID            string `json:"id"`
	WaitTimeoutMs *int   `json:"waitTimeoutMs"`

	Params struct {
		ExpiresIn      int      `json:"expiresIn"`
		AllowedOrigins []string `json:"allowedOrigins"`
		DeviceKey      string   `json:"deviceKey"`
		MaxUnits       int      `json:"maxUnits"`
		Label          string   `json:"label"`
	} `json:"params"`
	Text   string `json:"text"`
	Repeat []struct {
		Unit  string `json:"unit"`
		Times int    `json:"times"`
	} `json:"repeat"`
	Expect struct {
		Result         *AnalyzeResult             `json:"result"`
		Results        []AnalyzeResult            `json:"results"`
		PublishableKey *expectedKey               `json:"publishableKey"`
		Submission     *Submission                `json:"submission"`
		Submissions    []Submission               `json:"submissions"`
		AsyncResult    *AsyncResult               `json:"asyncResult"`
		KeyFetches     *int                       `json:"keyFetches"`
		Authorizations []string                   `json:"authorizations"`
		DeviceProofs   *int                       `json:"deviceProofs"`
		Segments       []int                      `json:"segments"`
		Models         []*string                  `json:"models"`
		Error          *expectedError             `json:"error"`
		Attempts       *int                       `json:"attempts"`
		Delays         []any                      `json:"delays"`
		Request        map[string]json.RawMessage `json:"request"`
	} `json:"expect"`
}

// A publishable key as the cases spell it. Their nulls are Go's zero values.
type expectedKey struct {
	ID             string   `json:"id"`
	Key            string   `json:"key"`
	ExpiresAt      string   `json:"expiresAt"`
	AllowedOrigins []string `json:"allowedOrigins"`
	DeviceKey      string   `json:"deviceKey"`
	MaxUnits       int      `json:"maxUnits"`
	Label          string   `json:"label"`
}

// text is the case's text: its text, then each of its repeat runs.
func (entry conformanceCase) text() string {
	var text strings.Builder
	text.WriteString(entry.Text)
	for _, run := range entry.Repeat {
		text.WriteString(strings.Repeat(run.Unit, run.Times))
	}
	return text.String()
}

// utf16Length counts as the cases do, with the standard library's encoder rather than the
// client's own counting.
func utf16Length(text string) int {
	return len(utf16.Encode([]rune(text)))
}

type expectedError struct {
	Class      string          `json:"class"`
	Code       *string         `json:"code"`
	Status     *int            `json:"status"`
	Message    *string         `json:"message"`
	HelpURL    *string         `json:"helpUrl"`
	Details    json.RawMessage `json:"details"`
	RetryAfter *float64        `json:"retryAfter"`
}

type recordedRequest struct {
	Method  string         `json:"method"`
	Path    string         `json:"path"`
	Headers map[string]any `json:"headers"`
	Body    string         `json:"body"`
	// What the server made of the request's DPoP header, when it had one.
	DeviceProof *struct {
		Valid      bool    `json:"valid"`
		Problem    *string `json:"problem"`
		Thumbprint string  `json:"thumbprint"`
		JTI        string  `json:"jti"`
	} `json:"deviceProof"`
}

// The cases name classes as Node does; here each is a type, and the base class is *Error.
func goTypeOf(class string) string {
	if class == "DetoxifyError" {
		return "*detoxify.Error"
	}
	return "*detoxify." + class
}

// asKind reports whether errors.As finds the kind a case names.
func asKind(err error, class string) bool {
	switch class {
	case "DetoxifyError":
		var target *Error
		return errors.As(err, &target)
	case "InvalidRequestError":
		var target *InvalidRequestError
		return errors.As(err, &target)
	case "AuthenticationError":
		var target *AuthenticationError
		return errors.As(err, &target)
	case "PermissionDeniedError":
		var target *PermissionDeniedError
		return errors.As(err, &target)
	case "QuotaExceededError":
		var target *QuotaExceededError
		return errors.As(err, &target)
	case "AccountSuspendedError":
		var target *AccountSuspendedError
		return errors.As(err, &target)
	case "RateLimitError":
		var target *RateLimitError
		return errors.As(err, &target)
	case "ServiceUnavailableError":
		var target *ServiceUnavailableError
		return errors.As(err, &target)
	case "NetworkError":
		var target *NetworkError
		return errors.As(err, &target)
	}
	return false
}

func closedPort(t *testing.T) int {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := listener.Addr().(*net.TCPAddr).Port
	listener.Close()
	return port
}

func controlCall(t *testing.T, method, url string, into any) {
	t.Helper()
	request, err := http.NewRequest(method, url, nil)
	if err != nil {
		t.Fatal(err)
	}
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if into != nil {
		if err := json.NewDecoder(response.Body).Decode(into); err != nil {
			t.Fatal(err)
		}
	}
}

func TestConformance(t *testing.T) {
	server := strings.TrimRight(os.Getenv("DETOXIFY_CONFORMANCE_URL"), "/")
	if server == "" {
		t.Skip("DETOXIFY_CONFORMANCE_URL is not set; start conformance/server.mjs and set it")
	}
	raw, err := os.ReadFile("../conformance/cases.json")
	if err != nil {
		t.Fatal(err)
	}
	var file conformanceFile
	if err := json.Unmarshal(raw, &file); err != nil {
		t.Fatal(err)
	}
	userAgent := regexp.MustCompile(file.UserAgent)

	if MaxTextLength != file.MaxTextLength {
		t.Errorf("MaxTextLength is %d, and the API's longest text %d", MaxTextLength, file.MaxTextLength)
	}
	if !reflect.DeepEqual(maxTextLengths, file.MaxTextLengths) {
		t.Errorf("the models' longest texts are %v, and the API's %v", maxTextLengths, file.MaxTextLengths)
	}
	for model, limit := range file.MaxTextLengths {
		if got := MaxTextLengthOf(model); got != limit {
			t.Errorf("MaxTextLengthOf(%q) is %d, want %d", model, got, limit)
		}
	}

	for _, entry := range file.Cases {
		t.Run(entry.Name, func(t *testing.T) {
			controlCall(t, http.MethodDelete, server+"/_requests/"+entry.Name, nil)

			// t.Setenv restores the variable afterwards; unsetting needs it set first.
			t.Setenv("DETOXIFY_API_KEY", entry.Env["DETOXIFY_API_KEY"])
			if entry.Env["DETOXIFY_API_KEY"] == "" {
				os.Unsetenv("DETOXIFY_API_KEY")
			}

			baseURL := server + "/case/" + entry.Name
			if entry.Connect == "refused" {
				baseURL = fmt.Sprintf("http://127.0.0.1:%d", closedPort(t))
			}
			var delays []float64
			options := []Option{
				WithBaseURL(baseURL),
				withSleep(func(_ context.Context, wait time.Duration) error {
					delays = append(delays, wait.Seconds())
					return nil
				}),
			}
			if entry.Client.APIKey != nil {
				options = append(options, WithAPIKey(*entry.Client.APIKey))
			}
			if entry.Client.MaxRetries != nil {
				options = append(options, WithMaxRetries(*entry.Client.MaxRetries))
			}
			if entry.Client.TimeoutMs != nil {
				options = append(options,
					WithTimeout(time.Duration(*entry.Client.TimeoutMs)*time.Millisecond))
			}
			if entry.Client.SplitLongTexts != nil {
				options = append(options, WithSplitLongTexts(*entry.Client.SplitLongTexts))
			}
			secrets := []string{file.APIKey}
			if entry.Client.Mode != nil {
				options = append(options, WithMode(Mode(*entry.Client.Mode)))
			}
			if entry.Client.PublishableKey != nil {
				options = append(options, WithPublishableKey(*entry.Client.PublishableKey))
				secrets = append(secrets, *entry.Client.PublishableKey)
			}
			keyFetches := 0
			if keys := entry.Client.PublishableKeys; keys != nil {
				secrets = append(secrets, keys...)
				// The keys in order, the last repeating. Each case calls from one goroutine.
				options = append(options, WithPublishableKeyFunc(func(context.Context) (string, error) {
					keyFetches++
					return keys[min(keyFetches, len(keys))-1], nil
				}))
			}
			var deviceKey *DeviceKey
			if entry.Client.DeviceKey {
				var err error
				if deviceKey, err = NewDeviceKey(); err != nil {
					t.Fatal(err)
				}
				options = append(options, WithDeviceKey(deviceKey))
			}
			if entry.Client.Model != "" {
				options = append(options, WithModel(entry.Client.Model))
			}
			var callOptions []AnalyzeOption
			if entry.Call.Model != "" {
				callOptions = append(callOptions, Model(entry.Call.Model))
			}
			text := entry.text()

			// New returns no error: a setup the client refuses is the error of its first call.
			var got, wanted any
			var err error
			switch entry.Method {
			case "", "analyze":
				got, err = New(options...).Analyze(context.Background(), text, callOptions...)
				wanted = entry.Expect.Result
			case "analyzeSegments":
				got, err = New(options...).AnalyzeSegments(context.Background(), text, callOptions...)
				wanted = entry.Expect.Results
			case "createPublishableKey":
				var key *PublishableKey
				key, err = New(options...).CreatePublishableKey(context.Background(), PublishableKeyParams{
					ExpiresIn:      time.Duration(entry.Params.ExpiresIn) * time.Second,
					AllowedOrigins: entry.Params.AllowedOrigins,
					DeviceKey:      entry.Params.DeviceKey,
					MaxUnits:       entry.Params.MaxUnits,
					Label:          entry.Params.Label,
				})
				if key != nil {
					got = &expectedKey{
						ID: key.ID, Key: key.Key, ExpiresAt: key.ExpiresAt,
						AllowedOrigins: key.AllowedOrigins, DeviceKey: key.DeviceKey,
						MaxUnits: key.MaxUnits, Label: key.Label,
					}
				}
				wanted = entry.Expect.PublishableKey
			case "submit":
				var submission Submission
				submission, err = New(options...).
					Submit(context.Background(), text, entry.Environment, callOptions...)
				got, wanted = &submission, entry.Expect.Submission
			case "submitLarge":
				got, err = New(options...).
					SubmitLarge(context.Background(), text, entry.Environment, callOptions...)
				wanted = entry.Expect.Submissions
			case "getResult":
				var result AsyncResult
				result, err = New(options...).GetResult(context.Background(), entry.ID)
				got, wanted = &result, entry.Expect.AsyncResult
			case "waitForResult":
				var waitOptions []WaitOption
				if entry.WaitTimeoutMs != nil {
					waitOptions = append(waitOptions,
						WaitTimeout(time.Duration(*entry.WaitTimeoutMs)*time.Millisecond))
				}
				var result AsyncResult
				result, err = New(options...).WaitForResult(context.Background(), entry.ID, waitOptions...)
				got, wanted = &result, entry.Expect.AsyncResult
			default:
				t.Fatalf("this runner has no method %q", entry.Method)
			}

			if want := entry.Expect.Error; want != nil {
				checkError(t, err, want, secrets)
			} else if err != nil {
				t.Fatalf("error %v, want a result", err)
			} else if !reflect.DeepEqual(got, wanted) {
				t.Errorf("result %+v, want %+v", got, wanted)
			}

			checkDelays(t, delays, entry.Expect.Delays)

			var requests []recordedRequest
			controlCall(t, http.MethodGet, server+"/_requests/"+entry.Name, &requests)
			if want := entry.Expect.Attempts; want != nil && len(requests) != *want {
				t.Errorf("%d attempts, want %d", len(requests), *want)
			}
			if wantRaw, ok := entry.Expect.Request["authorization"]; ok {
				var want *string
				json.Unmarshal(wantRaw, &want)
				var got *string
				if len(requests) > 0 {
					if value, ok := requests[0].Headers["authorization"].(string); ok {
						got = &value
					}
				}
				if !reflect.DeepEqual(got, want) {
					t.Errorf("authorization %v, want %v", deref(got), deref(want))
				}
			}
			if want := entry.Expect.KeyFetches; want != nil && keyFetches != *want {
				t.Errorf("%d key fetches, want %d", keyFetches, *want)
			}
			if want := entry.Expect.Authorizations; want != nil {
				got := []string{}
				for _, request := range requests {
					value, _ := request.Headers["authorization"].(string)
					got = append(got, value)
				}
				if !reflect.DeepEqual(got, want) {
					t.Errorf("authorizations %q, want %q", got, want)
				}
			}
			checkDeviceProofs(t, requests, entry.Expect.DeviceProofs, deviceKey)

			if entry.Method == "createPublishableKey" {
				wantBody := any(map[string]any{})
				if raw, ok := entry.Expect.Request["body"]; ok {
					json.Unmarshal(raw, &wantBody)
				}
				for i, request := range requests {
					var body any
					if err := json.Unmarshal([]byte(request.Body), &body); err != nil {
						t.Errorf("request %d: body is not JSON: %q", i, request.Body)
					}
					contentType, _ := request.Headers["content-type"].(string)
					agent, _ := request.Headers["user-agent"].(string)
					switch {
					case request.Method != "POST" || request.Path != "/v1/publishable-keys":
						t.Errorf("request %d: %s %s, want POST /v1/publishable-keys", i, request.Method, request.Path)
					case !strings.HasPrefix(contentType, "application/json"):
						t.Errorf("request %d: content-type %q", i, contentType)
					case !userAgent.MatchString(agent):
						t.Errorf("request %d: user-agent %q does not match %s", i, agent, file.UserAgent)
					case !reflect.DeepEqual(body, wantBody):
						t.Errorf("request %d: body %s, want exactly %v", i, request.Body, wantBody)
					}
				}
				return
			}

			if entry.Method == "getResult" || entry.Method == "waitForResult" {
				// A GET for the id as one segment of the path, with the key, and nothing in a body.
				wantPath := "/v1/results/" + entry.ID
				if raw, ok := entry.Expect.Request["path"]; ok {
					json.Unmarshal(raw, &wantPath)
				}
				for i, request := range requests {
					agent, _ := request.Headers["user-agent"].(string)
					_, typed := request.Headers["content-type"]
					switch {
					case request.Method != "GET" || request.Path != wantPath:
						t.Errorf("request %d: %s %s, want GET %s", i, request.Method, request.Path, wantPath)
					case request.Body != "" || typed:
						t.Errorf("request %d: a body %q or a content type, want neither", i, request.Body)
					case !userAgent.MatchString(agent):
						t.Errorf("request %d: user-agent %q does not match %s", i, agent, file.UserAgent)
					}
				}
				return
			}

			submitting := entry.Method == "submit" || entry.Method == "submitLarge"
			if raw, ok := entry.Expect.Request["body"]; ok {
				var want, first any
				json.Unmarshal(raw, &want)
				if len(requests) > 0 {
					json.Unmarshal([]byte(requests[0].Body), &first)
				}
				if !reflect.DeepEqual(first, want) {
					t.Errorf("the first request's body is not exactly %s", raw)
				}
			}

			// The model in force: the call's, else the client's, else none, and then none is sent.
			model := entry.Call.Model
			if model == "" {
				model = entry.Client.Model
			}
			var sent []string
			for i, request := range requests {
				var body any
				if err := json.Unmarshal([]byte(request.Body), &body); err != nil {
					t.Errorf("request %d: body is not JSON: %q", i, request.Body)
				}
				// Each request's model is the one listed for it, null for none; with none
				// listed, the model in force.
				wantModel := model
				if entry.Expect.Models != nil {
					wantModel = ""
					if i < len(entry.Expect.Models) {
						wantModel = deref(entry.Expect.Models[i])
					}
				}
				wantBody := map[string]any{}
				if wantModel != "" {
					wantBody["model"] = wantModel
				}
				// An environment is sent by submit, the one the call named, and by nothing else.
				if submitting {
					wantBody["environment"] = entry.Environment
				}
				// With segments listed, what each request's text must be is checked below.
				wantText := text
				if fields, ok := body.(map[string]any); ok && entry.Expect.Segments != nil {
					if segment, ok := fields["text"].(string); ok {
						wantText = segment
						sent = append(sent, segment)
					}
				}
				contentType, _ := request.Headers["content-type"].(string)
				agent, _ := request.Headers["user-agent"].(string)
				switch {
				case request.Method != "POST" || request.Path != "/v1/analyze":
					t.Errorf("request %d: %s %s, want POST /v1/analyze", i, request.Method, request.Path)
				case !strings.HasPrefix(contentType, "application/json"):
					t.Errorf("request %d: content-type %q", i, contentType)
				case !userAgent.MatchString(agent):
					t.Errorf("request %d: user-agent %q does not match %s", i, agent, file.UserAgent)
				}
				if wantBody["text"] = wantText; !reflect.DeepEqual(body, wantBody) {
					t.Errorf("request %d: body is not exactly %v, with the text, the model and the "+
						"environment expected", i, keysOf(wantBody))
				}
			}
			if want := entry.Expect.Models; want != nil && len(requests) != len(want) {
				t.Errorf("%d requests, want %d: one for each model listed", len(requests), len(want))
			}
			if entry.Expect.Segments != nil {
				lengths := []int{}
				for _, segment := range sent {
					lengths = append(lengths, utf16Length(segment))
				}
				if !reflect.DeepEqual(lengths, entry.Expect.Segments) {
					t.Errorf("segments of %v UTF-16 code units, want %v", lengths, entry.Expect.Segments)
				}
				if !strings.HasPrefix(text, strings.Join(sent, "")) {
					t.Error("the segments sent, joined, are not the start of the text")
				}
			}
		})
	}
}

// keysOf names a body's fields, without the text, which may be very long.
func keysOf(body map[string]any) []string {
	keys := []string{"text"}
	for _, key := range []string{"model", "environment"} {
		if _, named := body[key]; named {
			keys = append(keys, key)
		}
	}
	return keys
}

// checkDeviceProofs checks that every request carried a valid proof of its own, signed by
// the device key, when the case has one; and that none carried a DPoP header otherwise.
func checkDeviceProofs(t *testing.T, requests []recordedRequest, want *int, deviceKey *DeviceKey) {
	t.Helper()
	if want == nil {
		for i, request := range requests {
			if _, sent := request.Headers["dpop"]; sent {
				t.Errorf("request %d: a DPoP header, with no device key", i)
			}
		}
		return
	}
	if len(requests) != *want {
		t.Errorf("%d requests, want %d with a device proof", len(requests), *want)
	}
	seen := map[string]bool{}
	for i, request := range requests {
		proof := request.DeviceProof
		switch {
		case proof == nil:
			t.Errorf("request %d: no device proof", i)
		case !proof.Valid || proof.Problem != nil:
			t.Errorf("request %d: the device proof is not valid: %s", i, deref(proof.Problem))
		case proof.Thumbprint != deviceKey.Thumbprint():
			t.Errorf("request %d: thumbprint %q, want %q", i, proof.Thumbprint, deviceKey.Thumbprint())
		case proof.JTI == "" || seen[proof.JTI]:
			t.Errorf("request %d: jti %q is empty or was used before", i, proof.JTI)
		default:
			seen[proof.JTI] = true
		}
	}
}

func checkError(t *testing.T, err error, want *expectedError, secrets []string) {
	t.Helper()
	if err == nil {
		t.Fatalf("no error, want %s", want.Class)
	}
	if got := fmt.Sprintf("%T", err); got != goTypeOf(want.Class) {
		t.Errorf("type %s, want %s", got, goTypeOf(want.Class))
	}
	if !asKind(err, want.Class) {
		t.Errorf("errors.As does not find %s", want.Class)
	}
	var base *Error
	if !errors.As(err, &base) {
		t.Fatalf("errors.As does not find *Error in %T", err)
	}

	// The case's nulls are Go's zero values.
	if got, wanted := base.Code, deref(want.Code); got != wanted {
		t.Errorf("code %q, want %q", got, wanted)
	}
	wantStatus := 0
	if want.Status != nil {
		wantStatus = *want.Status
	}
	if base.Status != wantStatus {
		t.Errorf("status %d, want %d", base.Status, wantStatus)
	}
	if want.Message != nil && base.Message != *want.Message {
		t.Errorf("message %q, want %q", base.Message, *want.Message)
	}
	if got, wanted := base.HelpURL, deref(want.HelpURL); got != wanted {
		t.Errorf("help URL %q, want %q", got, wanted)
	}
	var wantDetails []ErrorDetail
	json.Unmarshal(want.Details, &wantDetails)
	if !reflect.DeepEqual(base.Details, wantDetails) {
		t.Errorf("details %+v, want %+v", base.Details, wantDetails)
	}
	wantRetryAfter := time.Duration(0)
	if want.RetryAfter != nil {
		wantRetryAfter = time.Duration(*want.RetryAfter * float64(time.Second))
	}
	if base.RetryAfter != wantRetryAfter {
		t.Errorf("retry after %s, want %s", base.RetryAfter, wantRetryAfter)
	}
	for _, form := range []string{err.Error(), fmt.Sprint(err), fmt.Sprintf("%+v", err), fmt.Sprintf("%#v", err)} {
		for _, secret := range secrets {
			if strings.Contains(form, secret) {
				t.Errorf("the error's string form contains a key: %s", form)
			}
		}
	}
}

// checkDelays compares the waits recorded with the case's: a number is exact seconds, and
// "backoff" is the n-th retry's backoff, within [0.25 * 2^n, 0.75 * 2^n] seconds.
func checkDelays(t *testing.T, got []float64, want []any) {
	t.Helper()
	if len(got) != len(want) {
		t.Fatalf("delays %v, want %v", got, want)
	}
	for n, planned := range want {
		switch planned := planned.(type) {
		case string:
			low, high := 0.25*math.Pow(2, float64(n)), 0.75*math.Pow(2, float64(n))
			if planned != "backoff" || got[n] < low || got[n] > high {
				t.Errorf("delay %d: %v s, want a backoff in [%v, %v]", n, got[n], low, high)
			}
		case float64:
			if got[n] != planned {
				t.Errorf("delay %d: %v s, want %v", n, got[n], planned)
			}
		}
	}
}

func deref(value *string) string {
	if value == nil {
		return ""
	}
	return *value
}
