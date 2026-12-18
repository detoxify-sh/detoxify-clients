package detoxify

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"regexp"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const okBody = `{"model":"original","scores":{"toxicity":0.9,"severe_toxicity":0.1,"obscene":0.2,` +
	`"threat":0.3,"insult":0.4,"identity_attack":0.5}}`

// server answers each request with the next of answers (the last repeating) and counts them.
func server(t *testing.T, answers ...func(http.ResponseWriter, *http.Request)) (*httptest.Server, *atomic.Int32) {
	t.Helper()
	var calls atomic.Int32
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n := int(calls.Add(1))
		answers[min(n, len(answers))-1](w, r)
	}))
	t.Cleanup(s.Close)
	return s, &calls
}

func ok(w http.ResponseWriter, _ *http.Request) { io.WriteString(w, okBody) }

func failing(status int, code string) func(http.ResponseWriter, *http.Request) {
	return func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(status)
		io.WriteString(w, `{"error":{"code":"`+code+`","message":"No."}}`)
	}
}

// allScores is the six scores, as the default model answers. The five a model may leave out
// are behind pointers, so results are compared with reflect.DeepEqual, not ==.
func allScores(toxicity, severeToxicity, obscene, threat, insult, identityAttack float64) Scores {
	return Scores{
		Toxicity: toxicity, SevereToxicity: &severeToxicity, Obscene: &obscene, Threat: &threat,
		Insult: &insult, IdentityAttack: &identityAttack,
	}
}

func noSleep(context.Context, time.Duration) error { return nil }

func TestAnalyzeReturnsTheScores(t *testing.T) {
	s, _ := server(t, ok)
	result, err := New(WithBaseURL(s.URL+"/"), WithAPIKey("")).Analyze(context.Background(), "hi")

	if err != nil {
		t.Fatal(err)
	}
	want := AnalyzeResult{Model: "original", Scores: allScores(0.9, 0.1, 0.2, 0.3, 0.4, 0.5)}
	if !reflect.DeepEqual(*result, want) {
		t.Errorf("%+v, want %+v", *result, want)
	}
}

func TestTheUserAgentNamesTheClientAndGo(t *testing.T) {
	var agent string
	s, _ := server(t, func(w http.ResponseWriter, r *http.Request) {
		agent = r.UserAgent()
		ok(w, r)
	})
	New(WithBaseURL(s.URL), WithAPIKey("")).Analyze(context.Background(), "hi")

	if !regexp.MustCompile(`^detoxify-sh-go/` + regexp.QuoteMeta(Version) + ` \(go/.+\)$`).MatchString(agent) {
		t.Errorf("user agent %q", agent)
	}
}

func TestAnEmptyKeyOverridesTheEnvironment(t *testing.T) {
	t.Setenv("DETOXIFY_API_KEY", "dtx_from_env")
	var authorization []string
	s, _ := server(t, func(w http.ResponseWriter, r *http.Request) {
		authorization = append(authorization, r.Header.Get("Authorization"))
		ok(w, r)
	})
	New(WithBaseURL(s.URL), WithAPIKey(""), WithCache(nil)).Analyze(context.Background(), "hi")
	New(WithBaseURL(s.URL), WithCache(nil)).Analyze(context.Background(), "hi")
	New(WithBaseURL(s.URL), WithAPIKey("dtx_given"), WithCache(nil)).Analyze(context.Background(), "hi")

	want := []string{"", "Bearer dtx_from_env", "Bearer dtx_given"}
	if strings.Join(authorization, "|") != strings.Join(want, "|") {
		t.Errorf("authorization %q, want %q", authorization, want)
	}
}

func TestResultsAreCachedAndCopied(t *testing.T) {
	s, calls := server(t, ok)
	client := New(WithBaseURL(s.URL), WithAPIKey(""))

	first, _ := client.Analyze(context.Background(), "hi")
	first.Scores.Toxicity = 42
	*first.Scores.Insult = 42
	second, err := client.Analyze(context.Background(), "hi")

	if err != nil || calls.Load() != 1 {
		t.Fatalf("%d requests, error %v", calls.Load(), err)
	}
	if second.Scores.Toxicity != 0.9 || *second.Scores.Insult != 0.4 {
		t.Error("a caller's change to a result reached the cache")
	}
	second.Scores.Toxicity = 7
	*second.Scores.Insult = 7
	third, _ := client.Analyze(context.Background(), "hi")
	if third.Scores.Toxicity != 0.9 || *third.Scores.Insult != 0.4 {
		t.Error("a cached result was handed out shared")
	}
	client.Analyze(context.Background(), "another text")
	if calls.Load() != 2 {
		t.Errorf("%d requests, want 2: a different text is a different result", calls.Load())
	}
}

func TestCachedResultsExpire(t *testing.T) {
	s, calls := server(t, ok)
	clock := &fakeClock{at: time.Unix(0, 0)}
	client := New(WithBaseURL(s.URL), WithAPIKey(""), withNow(clock.now),
		WithCache(&CacheOptions{MaxSize: 10, MaxAge: time.Minute}))

	client.Analyze(context.Background(), "hi")
	clock.at = clock.at.Add(time.Minute)
	client.Analyze(context.Background(), "hi")

	if calls.Load() != 2 {
		t.Errorf("%d requests, want 2", calls.Load())
	}
}

func TestTheDefaultCacheKeepsResultsSixHours(t *testing.T) {
	client := New(WithAPIKey(""))
	if client.cache == nil || client.cache.maxSize != 1000 || client.cache.maxAge != 6*time.Hour {
		t.Errorf("default cache %+v", client.cache)
	}
	// A MaxAge left at zero means the default, not "expire at once".
	client = New(WithAPIKey(""), WithCache(&CacheOptions{MaxSize: 5}))
	if client.cache.maxAge != DefaultCacheMaxAge {
		t.Errorf("max age %s", client.cache.maxAge)
	}
}

func TestTheCacheCanBeTurnedOff(t *testing.T) {
	for name, option := range map[string]Option{
		"nil":       WithCache(nil),
		"size zero": WithCache(&CacheOptions{MaxSize: 0, MaxAge: time.Hour}),
	} {
		t.Run(name, func(t *testing.T) {
			s, calls := server(t, ok)
			client := New(WithBaseURL(s.URL), WithAPIKey(""), option)

			client.Analyze(context.Background(), "hi")
			client.Analyze(context.Background(), "hi")
			if calls.Load() != 2 {
				t.Errorf("%d requests, want 2", calls.Load())
			}
		})
	}
}

func TestErrorsAreNotCached(t *testing.T) {
	s, calls := server(t, failing(400, "invalid_request"), ok)
	client := New(WithBaseURL(s.URL), WithAPIKey(""))

	if _, err := client.Analyze(context.Background(), "hi"); err == nil {
		t.Fatal("no error")
	}
	if _, err := client.Analyze(context.Background(), "hi"); err != nil {
		t.Fatal(err)
	}
	if calls.Load() != 2 {
		t.Errorf("%d requests, want 2", calls.Load())
	}
}

func TestEveryKindIsAnError(t *testing.T) {
	s, _ := server(t, func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(429)
		io.WriteString(w, `{"error":{"code":"quota_exceeded","message":"Used up.","help_url":"https://x.test/plan/"}}`)
	})
	_, err := New(WithBaseURL(s.URL), WithAPIKey("dtx_secret")).Analyze(context.Background(), "hi")

	var quota *QuotaExceededError
	var base *Error
	if !errors.As(err, &quota) || !errors.As(err, &base) {
		t.Fatalf("%T is not matched as both its kind and *Error", err)
	}
	if quota.HelpURL != "https://x.test/plan/" || base.Code != "quota_exceeded" || base.Status != 429 {
		t.Errorf("%+v", base)
	}
	if want := "detoxify: quota_exceeded (HTTP 429): Used up."; err.Error() != want {
		t.Errorf("%q, want %q", err.Error(), want)
	}
}

func TestANetworkErrorUnwrapsToItsCause(t *testing.T) {
	s, _ := server(t, ok)
	s.Close()
	_, err := New(WithBaseURL(s.URL), WithAPIKey(""), WithMaxRetries(0)).
		Analyze(context.Background(), "hi")

	var network *NetworkError
	if !errors.As(err, &network) || errors.Unwrap(errors.Unwrap(err)) == nil {
		t.Errorf("%T %v", err, err)
	}
}

func TestRetryAfterAsADate(t *testing.T) {
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	wait, given := parseRetryAfter(now.Add(90*time.Second).Format(http.TimeFormat), now)
	if !given || wait != 90*time.Second {
		t.Errorf("%s, %v", wait, given)
	}
	wait, given = parseRetryAfter(now.Add(-time.Hour).Format(http.TimeFormat), now)
	if !given || wait != 0 {
		t.Errorf("a past date: %s, %v", wait, given)
	}
	if _, given := parseRetryAfter("soon", now); given {
		t.Error("nonsense was read as a wait")
	}
}

func TestRetryAfterZeroRetriesAtOnce(t *testing.T) {
	s, _ := server(t, func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Retry-After", "0")
		failing(503, "overloaded")(w, nil)
	}, ok)
	var waits []time.Duration
	_, err := New(WithBaseURL(s.URL), WithAPIKey(""), withSleep(func(_ context.Context, d time.Duration) error {
		waits = append(waits, d)
		return nil
	})).Analyze(context.Background(), "hi")

	if err != nil || len(waits) != 1 || waits[0] != 0 {
		t.Errorf("waits %v, error %v", waits, err)
	}
}

func TestCancellingTheContextStopsTheWaitBeforeARetry(t *testing.T) {
	s, calls := server(t, failing(503, "overloaded"))
	ctx, cancel := context.WithCancel(context.Background())
	client := New(WithBaseURL(s.URL), WithAPIKey(""), withSleep(func(ctx context.Context, d time.Duration) error {
		cancel()
		return sleepFor(ctx, time.Hour)
	}))

	_, err := client.Analyze(ctx, "hi")
	if !errors.Is(err, context.Canceled) || calls.Load() != 1 {
		t.Errorf("error %v after %d requests", err, calls.Load())
	}
}

func TestACancelledContextIsNotANetworkError(t *testing.T) {
	s, _ := server(t, ok)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()

	_, err := New(WithBaseURL(s.URL), WithAPIKey(""), withSleep(noSleep)).Analyze(ctx, "hi")
	var network *NetworkError
	if !errors.Is(err, context.Canceled) || errors.As(err, &network) {
		t.Errorf("%T %v", err, err)
	}
}

func TestSettingsThatCannotWorkPanic(t *testing.T) {
	for name, option := range map[string]Option{
		"negative retries":    WithMaxRetries(-1),
		"zero timeout":        WithTimeout(0),
		"negative cache size": WithCache(&CacheOptions{MaxSize: -1}),
	} {
		t.Run(name, func(t *testing.T) {
			defer func() {
				if recover() == nil {
					t.Error("no panic")
				}
			}()
			New(option)
		})
	}
}

const oneScoreBody = `{"model":"textdetox","scores":{"toxicity":0.9}}`

// modelServer answers a request that names a model with that model's one score, any other
// as the default model does, and records each body as it was sent.
func modelServer(t *testing.T) (*httptest.Server, *[]string) {
	t.Helper()
	bodies := &[]string{}
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		*bodies = append(*bodies, string(raw))
		var body struct {
			Model *string `json:"model"`
		}
		json.Unmarshal(raw, &body)
		if body.Model == nil || *body.Model == "original" {
			ok(w, r)
			return
		}
		io.WriteString(w, `{"model":"`+*body.Model+`","scores":{"toxicity":0.9}}`)
	}))
	t.Cleanup(s.Close)
	return s, bodies
}

func TestAModelIsNamedForEveryCallAndACallMayNameAnother(t *testing.T) {
	s, bodies := modelServer(t)
	ctx := context.Background()
	client := New(WithBaseURL(s.URL), WithAPIKey(""), WithCache(nil), WithModel("textdetox"))

	client.Analyze(ctx, "hi")
	client.Analyze(ctx, "hi", Model("another"))
	client.AnalyzeSegments(ctx, "hi", Model("original"))
	// An empty name names no model: the client's is used, and with none the body is as it
	// always was.
	client.Analyze(ctx, "hi", Model(""))
	New(WithBaseURL(s.URL), WithAPIKey(""), WithCache(nil), WithModel("")).Analyze(ctx, "hi")
	New(WithBaseURL(s.URL), WithAPIKey(""), WithCache(nil)).Analyze(ctx, "hi")

	want := []string{
		`{"text":"hi","model":"textdetox"}`,
		`{"text":"hi","model":"another"}`,
		`{"text":"hi","model":"original"}`,
		`{"text":"hi","model":"textdetox"}`,
		`{"text":"hi"}`,
		`{"text":"hi"}`,
	}
	if !reflect.DeepEqual(*bodies, want) {
		t.Errorf("sent %q, want %q", *bodies, want)
	}
}

func TestAModelWithOneScoreLeavesTheOthersNil(t *testing.T) {
	s, _ := modelServer(t)
	result, err := New(WithBaseURL(s.URL), WithAPIKey(""), WithModel("textdetox")).
		Analyze(context.Background(), "hi")

	if err != nil {
		t.Fatal(err)
	}
	if want := (AnalyzeResult{Model: "textdetox", Scores: Scores{Toxicity: 0.9}}); !reflect.DeepEqual(*result, want) {
		t.Errorf("%+v, want %+v", *result, want)
	}
}

func TestReadingAResultDependsOnItsModel(t *testing.T) {
	insult := 0.3
	for body, want := range map[string]*AnalyzeResult{
		// Any model but the default: toxicity, and whichever of the rest are numbers.
		`{"model":"later","scores":{"toxicity":0.4,"insult":0.3,"new":0.5,"threat":"high","obscene":null}}`: {
			Model: "later", Scores: Scores{Toxicity: 0.4, Insult: &insult},
		},
		`{"model":"textdetox","scores":{"toxicity":0}}`:     {Model: "textdetox"},
		`{"model":"textdetox","scores":{"insult":0.3}}`:     nil,
		`{"model":"textdetox","scores":{"toxicity":"0.4"}}`: nil,
		`{"model":"textdetox","scores":{}}`:                 nil,
		`{"model":"textdetox","scores":null}`:               nil,
		`{"model":"textdetox","scores":[0.4]}`:              nil,
		`{"scores":{"toxicity":0.4}}`:                       nil,
		// The default model: all six, as it always was.
		`{"model":"original","scores":{"toxicity":0.4}}`: nil,
		`{"model":"original","scores":{"toxicity":0.9,"severe_toxicity":0.1,"obscene":0.2,` +
			`"threat":0.3,"insult":"0.4","identity_attack":0.5}}`: nil,
		okBody: {Model: "original", Scores: allScores(0.9, 0.1, 0.2, 0.3, 0.4, 0.5)},
	} {
		if got := readResult([]byte(body)); !reflect.DeepEqual(got, want) {
			t.Errorf("%s read as %+v, want %+v", body, got, want)
		}
	}
}

func TestTheCacheKeepsEachModelsResultForATextApart(t *testing.T) {
	s, bodies := modelServer(t)
	ctx := context.Background()
	client := New(WithBaseURL(s.URL), WithAPIKey(""))

	for round := 0; round < 2; round++ {
		none, err := client.Analyze(ctx, "hi")
		if err != nil || none.Model != "original" || none.Scores.Insult == nil {
			t.Fatalf("no model: %+v, error %v", none, err)
		}
		named, err := client.Analyze(ctx, "hi", Model("textdetox"))
		if err != nil || !reflect.DeepEqual(named.Scores, Scores{Toxicity: 0.9}) {
			t.Fatalf("textdetox: %+v, error %v", named, err)
		}
		original, err := client.Analyze(ctx, "hi", Model("original"))
		if err != nil || original.Scores.Insult == nil {
			t.Fatalf("original: %+v, error %v", original, err)
		}
	}
	// A text that looks like a model and a text is still only a text.
	client.Analyze(ctx, "9:textdetoxhi")
	client.Analyze(ctx, "-hi")

	want := []string{
		`{"text":"hi"}`,
		`{"text":"hi","model":"textdetox"}`,
		`{"text":"hi","model":"original"}`,
		`{"text":"9:textdetoxhi"}`,
		`{"text":"-hi"}`,
	}
	if !reflect.DeepEqual(*bodies, want) {
		t.Errorf("sent %q, want %q", *bodies, want)
	}
}

func TestAModelThePlanDoesNotIncludeIsPermissionDenied(t *testing.T) {
	s, calls := server(t, func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(403)
		io.WriteString(w, `{"error":{"code":"model_not_allowed","message":"No.",`+
			`"help_url":"https://console.example.test/plan/"}}`)
	})
	_, err := New(WithBaseURL(s.URL), WithAPIKey(""), withSleep(noSleep)).
		Analyze(context.Background(), "hi", Model("textdetox"))

	var denied *PermissionDeniedError
	if !errors.As(err, &denied) || denied.Code != "model_not_allowed" ||
		denied.HelpURL != "https://console.example.test/plan/" || calls.Load() != 1 {
		t.Errorf("error %v after %d requests", err, calls.Load())
	}
}
