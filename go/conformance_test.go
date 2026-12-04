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
	APIKey        string            `json:"apiKey"`
	UserAgent     string            `json:"userAgent"`
	MaxTextLength int               `json:"maxTextLength"`
	Cases         []conformanceCase `json:"cases"`
}

type conformanceCase struct {
	Name    string            `json:"name"`
	Connect string            `json:"connect"`
	Env     map[string]string `json:"env"`
	Client  struct {
		APIKey         *string `json:"apiKey"`
		MaxRetries     *int    `json:"maxRetries"`
		TimeoutMs      *int    `json:"timeoutMs"`
		SplitLongTexts *bool   `json:"splitLongTexts"`
	} `json:"client"`
	Method string `json:"method"`
	Text   string `json:"text"`
	Repeat []struct {
		Unit  string `json:"unit"`
		Times int    `json:"times"`
	} `json:"repeat"`
	Expect struct {
		Result   *AnalyzeResult             `json:"result"`
		Results  []AnalyzeResult            `json:"results"`
		Segments []int                      `json:"segments"`
		Error    *expectedError             `json:"error"`
		Attempts *int                       `json:"attempts"`
		Delays   []any                      `json:"delays"`
		Request  map[string]json.RawMessage `json:"request"`
	} `json:"expect"`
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
			text := entry.text()

			var got, wanted any
			var err error
			switch entry.Method {
			case "", "analyze":
				got, err = New(options...).Analyze(context.Background(), text)
				wanted = entry.Expect.Result
			case "analyzeSegments":
				got, err = New(options...).AnalyzeSegments(context.Background(), text)
				wanted = entry.Expect.Results
			default:
				t.Fatalf("this runner has no method %q", entry.Method)
			}

			if want := entry.Expect.Error; want != nil {
				checkError(t, err, want, file.APIKey)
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
			var sent []string
			for i, request := range requests {
				var body any
				if err := json.Unmarshal([]byte(request.Body), &body); err != nil {
					t.Errorf("request %d: body is not JSON: %q", i, request.Body)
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
				case !reflect.DeepEqual(body, map[string]any{"text": wantText}):
					t.Errorf("request %d: body is not exactly {text} with the text expected", i)
				}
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

func checkError(t *testing.T, err error, want *expectedError, apiKey string) {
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
		if strings.Contains(form, apiKey) {
			t.Errorf("the error's string form contains the API key: %s", form)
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
