package detoxify

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"reflect"
	"strings"
	"testing"
	"time"
)

const pendingBody = `{"id":"abc","status":"pending"}`

func pending(w http.ResponseWriter, _ *http.Request) { io.WriteString(w, pendingBody) }

// submitServer answers a request that names an environment with a 202 and any other with
// scores, and lists what each named ("none" for no environment).
func submitServer(t *testing.T) (string, *[]string) {
	t.Helper()
	sent := []string{}
	s, _ := server(t, func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Environment string `json:"environment"`
		}
		json.NewDecoder(r.Body).Decode(&body)
		if body.Environment == "" {
			sent = append(sent, "none")
			ok(w, r)
			return
		}
		sent = append(sent, body.Environment)
		w.WriteHeader(http.StatusAccepted)
		io.WriteString(w, `{"id":"`+strings.Repeat("a", 64)+`","status":"pending",`+
			`"environment":"`+body.Environment+`"}`)
	})
	return s.URL, &sent
}

func TestSubmitIsNeverAnsweredFromTheCacheAndNeverFillsIt(t *testing.T) {
	address, sent := submitServer(t)
	ctx := context.Background()

	for name, option := range map[string]Option{
		"memory": WithCache(&CacheOptions{MaxSize: 10}),
		"store":  WithCacheStore(newMapStore()),
	} {
		t.Run(name, func(t *testing.T) {
			*sent = nil
			client := New(WithBaseURL(address), WithAPIKey("dtx_test"), option)

			// A result in the cache is not an answer to Submit: the call must reach the API.
			client.Analyze(ctx, "hello")
			first, err := client.Submit(ctx, "hello", "production")
			if err != nil {
				t.Fatal(err)
			}
			client.Submit(ctx, "hello", "production")
			want := Submission{ID: strings.Repeat("a", 64), Status: StatusPending, Environment: "production"}
			if first != want {
				t.Errorf("%+v, want %+v", first, want)
			}

			// And a submission is not a result: Analyze of a text only submitted still asks.
			client.Submit(ctx, "another", "development")
			client.Analyze(ctx, "another")
			// And once more, from the cache this time.
			client.Analyze(ctx, "another")

			if want := []string{"none", "production", "production", "development", "none"}; !reflect.DeepEqual(*sent, want) {
				t.Errorf("sent %q, want %q", *sent, want)
			}
		})
	}
}

func TestGetResultSendsAGetWithNoBodyAndNoContentType(t *testing.T) {
	var got *http.Request
	var body []byte
	s, _ := server(t, func(w http.ResponseWriter, r *http.Request) {
		got = r
		body, _ = io.ReadAll(r.Body)
		pending(w, r)
	})
	result, err := New(WithBaseURL(s.URL), WithAPIKey("dtx_test")).GetResult(context.Background(), "abc")

	if err != nil {
		t.Fatal(err)
	}
	if want := (AsyncResult{ID: "abc", Status: StatusPending}); !reflect.DeepEqual(result, want) {
		t.Errorf("%+v, want %+v", result, want)
	}
	if got.Method != http.MethodGet || got.URL.Path != "/v1/results/abc" {
		t.Errorf("%s %s, want GET /v1/results/abc", got.Method, got.URL.Path)
	}
	if len(body) != 0 || got.ContentLength != 0 {
		t.Errorf("a body of %d bytes (content length %d), want none", len(body), got.ContentLength)
	}
	if _, typed := got.Header["Content-Type"]; typed {
		t.Error("a content type, with no body")
	}
	if got.Header.Get("Authorization") != "Bearer dtx_test" {
		t.Errorf("authorization %q", got.Header.Get("Authorization"))
	}
}

func TestAnIDIsOneSegmentOfThePathWhateverItHolds(t *testing.T) {
	for id, want := range map[string]string{
		"AZaz09-._~":   "AZaz09-._~",
		"a/b c?é":      "a%2Fb%20c%3F%C3%A9",
		"!$&'()*+,;=":  "%21%24%26%27%28%29%2A%2B%2C%3B%3D",
		":@%#[]":       "%3A%40%25%23%5B%5D",
		"../analyze":   "..%2Fanalyze",
		"\x00\xff\x7f": "%00%FF%7F",
	} {
		if got := pathSegment(id); got != want {
			t.Errorf("pathSegment(%q) is %q, want %q", id, got, want)
		}
	}
}

func TestACompletedAndAFailedResultAreBothReturned(t *testing.T) {
	s, _ := server(t,
		func(w http.ResponseWriter, _ *http.Request) {
			io.WriteString(w, `{"id":"abc","status":"completed","result":`+okBody+`}`)
		},
		func(w http.ResponseWriter, _ *http.Request) {
			io.WriteString(w, `{"id":"abc","status":"failed",`+
				`"error":{"code":"analysis_timeout","message":"Too slow."}}`)
		})
	client := New(WithBaseURL(s.URL), WithAPIKey("dtx_test"))

	completed, err := client.GetResult(context.Background(), "abc")
	want := AsyncResult{ID: "abc", Status: StatusCompleted, Result: &AnalyzeResult{
		Model: "detoxify", Scores: allScores(0.9, 0.1, 0.2, 0.3, 0.4, 0.5),
	}}
	if err != nil || !reflect.DeepEqual(completed, want) {
		t.Errorf("%+v (error %v), want %+v", completed, err, want)
	}
	failed, err := client.GetResult(context.Background(), "abc")
	want = AsyncResult{ID: "abc", Status: StatusFailed,
		Error: &ResultError{Code: "analysis_timeout", Message: "Too slow."}}
	if err != nil || !reflect.DeepEqual(failed, want) {
		t.Errorf("%+v (error %v), want %+v", failed, err, want)
	}
}

func TestACallWithNoEnvironmentOrNoIDIsRefusedBeforeSending(t *testing.T) {
	s, calls := server(t, ok)
	client := New(WithBaseURL(s.URL), WithAPIKey("dtx_test"))
	ctx := context.Background()

	_, noEnvironment := client.Submit(ctx, "hello", "")
	_, noEnvironmentLarge := client.SubmitLarge(ctx, "hello", "", Model("unbiased"))
	_, noID := client.GetResult(ctx, "")
	_, noIDToWaitFor := client.WaitForResult(ctx, "")

	for name, err := range map[string]error{
		"Submit": noEnvironment, "SubmitLarge": noEnvironmentLarge,
		"GetResult": noID, "WaitForResult": noIDToWaitFor,
	} {
		// A plain *Error, not a kind: least of all a network error, for want of a status.
		failure, plain := err.(*Error)
		if !plain || failure.Code != "invalid_configuration" || failure.Status != 0 {
			t.Errorf("%s: error %#v, want an *Error of code invalid_configuration", name, err)
		}
	}
	if calls.Load() != 0 {
		t.Errorf("%d requests, want none", calls.Load())
	}
}

func TestAnAPIKeyInClientModeIsEveryAsynchronousCallsError(t *testing.T) {
	s, calls := server(t, ok)
	client := New(WithBaseURL(s.URL), WithMode(ModeClient), WithAPIKey("dtx_secret"))
	ctx := context.Background()

	_, submit := client.Submit(ctx, "hello", "production")
	_, large := client.SubmitLarge(ctx, "hello", "production")
	_, get := client.GetResult(ctx, "abc")
	_, wait := client.WaitForResult(ctx, "abc")

	for _, err := range []error{submit, large, get, wait} {
		failure, plain := err.(*Error)
		if !plain || failure.Code != "invalid_configuration" || strings.Contains(err.Error(), "dtx_secret") {
			t.Errorf("error %v, want an *Error of code invalid_configuration without the key", err)
		}
	}
	if calls.Load() != 0 {
		t.Errorf("%d requests, want none", calls.Load())
	}
}

func TestSubmitLargeSplitsAtTheModelsLimitWhateverTheSplitOptionSays(t *testing.T) {
	address, sent := submitServer(t)
	text := strings.Repeat("A short text. ", 160)
	client := New(WithBaseURL(address), WithAPIKey("dtx_test"), WithSplitLongTexts(false))

	whole, err := client.SubmitLarge(context.Background(), text, "production")
	if err != nil || len(whole) != 1 {
		t.Fatalf("%d submissions (error %v), want 1: the text fits the default model", len(whole), err)
	}
	cut, err := client.SubmitLarge(context.Background(), text, "production", Model("unbiased"))
	if err != nil || len(cut) != 2 || len(*sent) != 3 {
		t.Errorf("%d submissions in %d requests (error %v), want 2 in 3", len(cut), len(*sent), err)
	}
}

func TestTheWaitEndsWhenTheContextIsCancelled(t *testing.T) {
	s, calls := server(t, pending)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// A sleep that does not watch the context, so that it is the wait that must.
	client := New(WithBaseURL(s.URL), WithAPIKey("dtx_test"),
		withSleep(func(context.Context, time.Duration) error {
			cancel()
			return nil
		}))
	_, err := client.WaitForResult(ctx, "abc")

	if !errors.Is(err, context.Canceled) || calls.Load() != 1 {
		t.Errorf("error %v after %d requests, want context.Canceled after 1", err, calls.Load())
	}
}

func TestTheRealWaitIsCutShortByTheContext(t *testing.T) {
	s, _ := server(t, pending)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()

	started := time.Now()
	_, err := New(WithBaseURL(s.URL), WithAPIKey("dtx_test")).WaitForResult(ctx, "abc")

	if !errors.Is(err, context.DeadlineExceeded) || time.Since(started) > 400*time.Millisecond {
		t.Errorf("error %v after %s, want the context's own, before the first wait is over",
			err, time.Since(started))
	}
}

func TestGivingUpTheWaitSaysHowLongItWaited(t *testing.T) {
	s, calls := server(t, pending)
	var waits []time.Duration
	client := New(WithBaseURL(s.URL), WithAPIKey("dtx_test"),
		withSleep(func(_ context.Context, wait time.Duration) error {
			waits = append(waits, wait)
			return nil
		}))

	_, err := client.WaitForResult(context.Background(), "abc", WaitTimeout(time.Second))

	// A plain *Error: with no status it must still not be taken for a network problem.
	failure, plain := err.(*Error)
	if !plain || failure.Code != "wait_timeout" || failure.Status != 0 ||
		!strings.Contains(failure.Message, "0.5 seconds") {
		t.Errorf("error %#v, want an *Error of code wait_timeout naming 0.5 seconds", err)
	}
	var network *NetworkError
	if errors.As(err, &network) {
		t.Error("a wait that ran out is not a network error")
	}
	if !reflect.DeepEqual(waits, []time.Duration{500 * time.Millisecond}) || calls.Load() != 2 {
		t.Errorf("waits %v and %d requests, want one of 0.5 s and 2", waits, calls.Load())
	}
}

func TestTheWaitsDoubleToFiveSecondsAndTheDefaultLimitIsAMinute(t *testing.T) {
	s, calls := server(t, pending)
	var waits []float64
	client := New(WithBaseURL(s.URL), WithAPIKey("dtx_test"),
		withSleep(func(_ context.Context, wait time.Duration) error {
			waits = append(waits, wait.Seconds())
			return nil
		}))

	_, err := client.WaitForResult(context.Background(), "abc")

	// 0.5 + 1 + 2 + 4 is 7.5, and ten more of 5 is 57.5: an eleventh would pass 60.
	want := append([]float64{0.5, 1, 2, 4}, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5)
	var failure *Error
	if !errors.As(err, &failure) || failure.Code != "wait_timeout" ||
		!strings.Contains(failure.Message, "57.5 seconds") {
		t.Errorf("error %v, want wait_timeout after 57.5 seconds", err)
	}
	if !reflect.DeepEqual(waits, want) || int(calls.Load()) != len(want)+1 {
		t.Errorf("waits %v in %d requests, want %v", waits, calls.Load(), want)
	}
}

func TestAnAsynchronousCallThePlanLacksIsPermissionDenied(t *testing.T) {
	s, calls := server(t, func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(403)
		io.WriteString(w, `{"error":{"code":"plan_required","message":"No.",`+
			`"help_url":"https://console.example.test/plan/"}}`)
	})
	_, err := New(WithBaseURL(s.URL), WithAPIKey("dtx_test"), withSleep(noSleep)).
		Submit(context.Background(), "hi", "production")

	var denied *PermissionDeniedError
	if !errors.As(err, &denied) || denied.Code != "plan_required" ||
		denied.HelpURL != "https://console.example.test/plan/" || calls.Load() != 1 {
		t.Errorf("error %v after %d requests", err, calls.Load())
	}
}
