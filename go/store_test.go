package detoxify

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"reflect"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"
)

// cacheFile is conformance/cache.json: what every client's pluggable cache must do.
type cacheFile struct {
	KeyPrefix      string `json:"keyPrefix"`
	ModelKeyPrefix string `json:"modelKeyPrefix"`
	TTLSeconds     int    `json:"ttlSeconds"`
	TimeoutMs      int    `json:"timeoutMs"`
	Keys           []struct {
		BaseURL string `json:"baseUrl"`
		Text    string `json:"text"`
		Key     string `json:"key"`
	} `json:"keys"`
	ModelKeys []struct {
		BaseURL string `json:"baseUrl"`
		Model   string `json:"model"`
		Text    string `json:"text"`
		Key     string `json:"key"`
	} `json:"modelKeys"`
	Values []struct {
		Value  string        `json:"value"`
		Result AnalyzeResult `json:"result"`
	} `json:"values"`
	InvalidValues []string `json:"invalidValues"`
	SQL           struct {
		Table       string            `json:"table"`
		Dialects    []SQLDialect      `json:"dialects"`
		CreateTable string            `json:"createTable"`
		Get         string            `json:"get"`
		Set         map[string]string `json:"set"`
		Purge       string            `json:"purge"`
	} `json:"sql"`
}

func readCacheFile(t *testing.T) cacheFile {
	t.Helper()
	raw, err := os.ReadFile("../conformance/cache.json")
	if err != nil {
		t.Fatal(err)
	}
	var file cacheFile
	if err := json.Unmarshal(raw, &file); err != nil {
		t.Fatal(err)
	}
	if len(file.Keys) == 0 || len(file.ModelKeys) == 0 || len(file.Values) == 0 ||
		len(file.InvalidValues) == 0 {
		t.Fatal("cache.json has no keys, model keys, values or invalid values")
	}
	return file
}

// mapStore is a store in memory that records what it was asked, and can be made to fail.
type mapStore struct {
	mu      sync.Mutex
	entries map[string]string
	ttls    []time.Duration
	gets    int
	getErr  error
	setErr  error
}

func newMapStore() *mapStore { return &mapStore{entries: map[string]string{}} }

func (s *mapStore) Get(_ context.Context, key string) (string, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.gets++
	if s.getErr != nil {
		return "", false, s.getErr
	}
	value, found := s.entries[key]
	return value, found, nil
}

func (s *mapStore) Set(_ context.Context, key, value string, ttl time.Duration) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.setErr != nil {
		return s.setErr
	}
	s.entries[key] = value
	s.ttls = append(s.ttls, ttl)
	return nil
}

// funcStore is a store made of two functions.
type funcStore struct {
	get func(ctx context.Context, key string) (string, bool, error)
	set func(ctx context.Context, key, value string, ttl time.Duration) error
}

func (s funcStore) Get(ctx context.Context, key string) (string, bool, error) {
	return s.get(ctx, key)
}

func (s funcStore) Set(ctx context.Context, key, value string, ttl time.Duration) error {
	return s.set(ctx, key, value, ttl)
}

// heard collects what a cache-error handler is told.
type heard struct {
	mu     sync.Mutex
	events []string
	errs   []error
}

func (h *heard) handler(operation CacheOperation, err error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.events = append(h.events, string(operation))
	h.errs = append(h.errs, err)
}

func (h *heard) list() string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return strings.Join(h.events, ",")
}

const okEncoded = `{"model":"original","scores":{"toxicity":0.9,"severe_toxicity":0.1,"obscene":0.2,` +
	`"threat":0.3,"insult":0.4,"identity_attack":0.5}}`

func TestTheSharedConstantsAreTheSpecs(t *testing.T) {
	file := readCacheFile(t)
	if CacheKeyPrefix != file.KeyPrefix {
		t.Errorf("prefix %q, want %q", CacheKeyPrefix, file.KeyPrefix)
	}
	if ModelCacheKeyPrefix != file.ModelKeyPrefix {
		t.Errorf("a model's prefix %q, want %q", ModelCacheKeyPrefix, file.ModelKeyPrefix)
	}
	if DefaultCacheMaxAge != time.Duration(file.TTLSeconds)*time.Second {
		t.Errorf("lifetime %s, want %d seconds", DefaultCacheMaxAge, file.TTLSeconds)
	}
	if DefaultCacheTimeout != time.Duration(file.TimeoutMs)*time.Millisecond {
		t.Errorf("timeout %s, want %d ms", DefaultCacheTimeout, file.TimeoutMs)
	}
	if DefaultCacheTable != file.SQL.Table {
		t.Errorf("table %q, want %q", DefaultCacheTable, file.SQL.Table)
	}
}

func TestCacheKeysAreTheSharedOnes(t *testing.T) {
	for _, entry := range readCacheFile(t).Keys {
		if got := CacheKey(entry.BaseURL, entry.Text); got != entry.Key {
			t.Errorf("CacheKey(%q, %q) = %q, want %q", entry.BaseURL, entry.Text, got, entry.Key)
		}
		// The address is the same with slashes at its end.
		if got := CacheKey(entry.BaseURL+"//", entry.Text); got != entry.Key {
			t.Errorf("with slashes: %q, want %q", got, entry.Key)
		}
	}
}

func TestCacheKeysOfARequestThatNamesAModelAreTheSharedOnes(t *testing.T) {
	file := readCacheFile(t)
	for _, entry := range file.ModelKeys {
		if got := ModelCacheKey(entry.BaseURL, entry.Model, entry.Text); got != entry.Key {
			t.Errorf("ModelCacheKey(%q, %q, %q) = %q, want %q",
				entry.BaseURL, entry.Model, entry.Text, got, entry.Key)
		}
		if got := ModelCacheKey(entry.BaseURL+"//", entry.Model, entry.Text); got != entry.Key {
			t.Errorf("with slashes: %q, want %q", got, entry.Key)
		}
	}
	// With no model the key is the one it always was.
	for _, entry := range file.Keys {
		if got := ModelCacheKey(entry.BaseURL, "", entry.Text); got != entry.Key {
			t.Errorf("ModelCacheKey(%q, \"\", %q) = %q, want %q", entry.BaseURL, entry.Text, got, entry.Key)
		}
	}
}

func TestTheClientAsksTheStoreForTheSharedKeysOfAModel(t *testing.T) {
	for _, entry := range readCacheFile(t).ModelKeys {
		var asked []string
		store := funcStore{
			get: func(_ context.Context, key string) (string, bool, error) {
				asked = append(asked, "get "+key)
				return "", false, nil
			},
			set: func(_ context.Context, key, _ string, _ time.Duration) error {
				asked = append(asked, "set "+key)
				return nil
			},
		}
		s, _ := modelServer(t)
		client := New(WithBaseURL(entry.BaseURL+"/"), WithAPIKey(""), WithCacheStore(store),
			WithHTTPClient(&http.Client{Transport: redirect{s.URL}}))
		if _, err := client.Analyze(context.Background(), entry.Text, Model(entry.Model)); err != nil {
			t.Fatal(err)
		}
		if want := "get " + entry.Key + ",set " + entry.Key; strings.Join(asked, ",") != want {
			t.Errorf("asked %q, want %q", asked, want)
		}
	}
}

func TestAStoreKeepsANamedModelsResultsUnderKeysOfTheirOwn(t *testing.T) {
	s, bodies := modelServer(t)
	store := newMapStore()
	ctx := context.Background()
	client := New(WithBaseURL(s.URL), WithAPIKey(""), WithCacheStore(store))

	// Each twice: the second is answered by the store.
	for round := 0; round < 2; round++ {
		none, err := client.Analyze(ctx, "hello")
		if err != nil || none.Model != "original" {
			t.Fatalf("no model: %+v, error %v", none, err)
		}
		named, err := client.Analyze(ctx, "hello", Model("textdetox"))
		want := AnalyzeResult{Model: "textdetox", Scores: Scores{Toxicity: 0.9}}
		if err != nil || !reflect.DeepEqual(*named, want) {
			t.Fatalf("textdetox: %+v, error %v", named, err)
		}
	}

	if want := []string{`{"text":"hello"}`, `{"text":"hello","model":"textdetox"}`}; !reflect.DeepEqual(*bodies, want) {
		t.Errorf("sent %q, want %q", *bodies, want)
	}
	want := map[string]string{
		CacheKey(s.URL, "hello"):                   okEncoded,
		ModelCacheKey(s.URL, "textdetox", "hello"): oneScoreBody,
	}
	if !reflect.DeepEqual(store.entries, want) {
		t.Errorf("the store holds %q, want %q", store.entries, want)
	}
	for key := range store.entries {
		if !strings.HasPrefix(key, CacheKeyPrefix) && !strings.HasPrefix(key, ModelCacheKeyPrefix) {
			t.Errorf("a key with neither prefix: %q", key)
		}
	}
}

func TestTheClientAsksTheStoreForTheSharedKeys(t *testing.T) {
	for _, entry := range readCacheFile(t).Keys {
		var asked []string
		store := funcStore{
			get: func(_ context.Context, key string) (string, bool, error) {
				asked = append(asked, "get "+key)
				return "", false, nil
			},
			set: func(_ context.Context, key, _ string, _ time.Duration) error {
				asked = append(asked, "set "+key)
				return nil
			},
		}
		s, _ := server(t, ok)
		// The key is of the address the client is given, so the test's server is reached
		// through a transport and the client keeps the address under test.
		client := New(WithBaseURL(entry.BaseURL+"/"), WithAPIKey(""), WithCacheStore(store),
			WithHTTPClient(&http.Client{Transport: redirect{s.URL}}))
		if _, err := client.Analyze(context.Background(), entry.Text); err != nil {
			t.Fatal(err)
		}
		if want := "get " + entry.Key + ",set " + entry.Key; strings.Join(asked, ",") != want {
			t.Errorf("asked %q, want %q", asked, want)
		}
	}
}

// redirect sends every request to another address: the test's server.
type redirect struct{ to string }

func (r redirect) RoundTrip(request *http.Request) (*http.Response, error) {
	target, err := http.NewRequestWithContext(
		request.Context(), request.Method, r.to+request.URL.Path, request.Body)
	if err != nil {
		return nil, err
	}
	target.Header = request.Header
	return http.DefaultTransport.RoundTrip(target)
}

func TestSharedValuesAreReadAsTheirResults(t *testing.T) {
	for _, entry := range readCacheFile(t).Values {
		s, calls := server(t, ok)
		store := newMapStore()
		store.entries[CacheKey(s.URL, "hi")] = entry.Value

		result, err := New(WithBaseURL(s.URL), WithAPIKey(""), WithCacheStore(store)).
			Analyze(context.Background(), "hi")
		if err != nil || calls.Load() != 0 {
			t.Fatalf("%q: %d requests, error %v", entry.Value, calls.Load(), err)
		}
		if !reflect.DeepEqual(*result, entry.Result) {
			t.Errorf("%q read as %+v, want %+v", entry.Value, *result, entry.Result)
		}
	}
}

func TestAResultIsWrittenCompactlyAsTheAPIsJSON(t *testing.T) {
	// The first shared value is in the form every client writes.
	entry := readCacheFile(t).Values[0]
	written, err := encodeResult(&entry.Result)
	if err != nil || written != entry.Value {
		t.Errorf("wrote %q (%v), want %q", written, err, entry.Value)
	}
}

func TestEverySharedValuesResultIsWrittenWithTheScoresItHasInTheAPIsOrder(t *testing.T) {
	for _, entry := range readCacheFile(t).Values {
		written, err := encodeResult(&entry.Result)
		if err != nil {
			t.Fatalf("%q: %v", entry.Value, err)
		}
		if read := readResult([]byte(written)); read == nil || !reflect.DeepEqual(*read, entry.Result) {
			t.Errorf("%q was written as %q, which reads as %+v", entry.Value, written, read)
		}
		// Compactly, and nothing the result has not: the fields in the API's order.
		order := regexp.MustCompile(`^\{"model":"[^"]*","scores":\{"toxicity":[^,"]+(,"severe_toxicity":[^,"]+)?` +
			`(,"obscene":[^,"]+)?(,"threat":[^,"]+)?(,"insult":[^,"]+)?(,"identity_attack":[^,"]+)?` +
			`(,"sexual_explicit":[^,"]+)?\}\}$`)
		if !order.MatchString(written) {
			t.Errorf("%q was written as %q", entry.Value, written)
		}
	}
}

func TestAResultWithOneScoreIsWrittenWithOnlyThatScore(t *testing.T) {
	written, err := encodeResult(&AnalyzeResult{Model: "textdetox", Scores: Scores{Toxicity: 0.9}})
	if err != nil || written != oneScoreBody {
		t.Errorf("wrote %q (%v), want %q", written, err, oneScoreBody)
	}
	// A score of 0 is a score: only one the model did not return is left out.
	zero, insult := 0.0, 0.7
	written, err = encodeResult(&AnalyzeResult{
		Model: "a-later-model", Scores: Scores{Toxicity: 0, Obscene: &zero, Insult: &insult},
	})
	want := `{"model":"a-later-model","scores":{"toxicity":0,"obscene":0,"insult":0.7}}`
	if err != nil || written != want {
		t.Errorf("wrote %q (%v), want %q", written, err, want)
	}
}

func TestInvalidValuesAreAMissAndAreReplaced(t *testing.T) {
	for _, invalid := range readCacheFile(t).InvalidValues {
		s, calls := server(t, ok)
		store := newMapStore()
		key := CacheKey(s.URL, "hi")
		store.entries[key] = invalid
		var errs heard

		result, err := New(WithBaseURL(s.URL), WithAPIKey(""), WithCacheStore(store),
			WithCacheErrorHandler(errs.handler)).Analyze(context.Background(), "hi")
		if err != nil || calls.Load() != 1 {
			t.Fatalf("%q: %d requests, error %v", invalid, calls.Load(), err)
		}
		if result.Scores.Toxicity != 0.9 {
			t.Errorf("%q: result %+v", invalid, *result)
		}
		if store.entries[key] != okEncoded {
			t.Errorf("%q was left as %q", invalid, store.entries[key])
		}
		if errs.list() != "" {
			t.Errorf("%q was reported as a failure: %s", invalid, errs.list())
		}
	}
}

func TestTwoClientsShareAStoreAndItNeverHoldsTheText(t *testing.T) {
	s, calls := server(t, ok)
	store := newMapStore()
	text := "a secret thing somebody wrote"
	options := []Option{WithBaseURL(s.URL), WithAPIKey(""), WithCacheStore(store)}

	first, err := New(options...).Analyze(context.Background(), text)
	if err != nil {
		t.Fatal(err)
	}
	second, err := New(options...).Analyze(context.Background(), text)
	if err != nil || calls.Load() != 1 {
		t.Fatalf("%d requests, error %v", calls.Load(), err)
	}
	if !reflect.DeepEqual(first, second) {
		t.Errorf("%+v from the store, %+v from the API", *second, *first)
	}
	if len(store.entries) != 1 || store.entries[CacheKey(s.URL, text)] != okEncoded {
		t.Errorf("the store holds %q", store.entries)
	}
	for key, value := range store.entries {
		if strings.Contains(key+value, "secret") {
			t.Errorf("the store holds the text: %q = %q", key, value)
		}
	}
	if len(store.ttls) != 1 || store.ttls[0] != 6*time.Hour {
		t.Errorf("kept for %v, want six hours", store.ttls)
	}
}

func TestAStoreReplacesTheMemoryCacheAndTheLaterOptionDecides(t *testing.T) {
	s, calls := server(t, ok)
	forgetful := funcStore{
		get: func(context.Context, string) (string, bool, error) { return "", false, nil },
		set: func(context.Context, string, string, time.Duration) error { return nil },
	}
	base := []Option{WithBaseURL(s.URL), WithAPIKey("")}

	client := New(append(base, WithCacheStore(forgetful))...)
	client.Analyze(context.Background(), "hi")
	client.Analyze(context.Background(), "hi")
	if calls.Load() != 2 {
		t.Errorf("%d requests, want 2: with a store nothing is kept in memory", calls.Load())
	}

	for name, options := range map[string][]Option{
		"WithCache after":       {WithCacheStore(forgetful), WithCache(&CacheOptions{MaxSize: 10})},
		"WithCacheStore(nil)":   {WithCacheStore(forgetful), WithCacheStore(nil)},
		"WithCacheStore before": {WithCacheStore(forgetful), WithCache(&CacheOptions{MaxSize: 1})},
	} {
		before := calls.Load()
		client := New(append(base, options...)...)
		client.Analyze(context.Background(), "hi")
		client.Analyze(context.Background(), "hi")
		if calls.Load()-before != 1 {
			t.Errorf("%s: %d requests, want 1 from the memory cache", name, calls.Load()-before)
		}
	}

	before := calls.Load()
	store := newMapStore()
	client = New(append(base, WithCache(nil), WithCacheStore(store))...)
	client.Analyze(context.Background(), "hi")
	client.Analyze(context.Background(), "hi")
	if calls.Load()-before != 1 {
		t.Errorf("%d requests, want 1: a store given after WithCache(nil) is used", calls.Load()-before)
	}
}

func TestAnErrorIsNotKeptInAStore(t *testing.T) {
	s, calls := server(t, failing(400, "invalid_request"), ok)
	store := newMapStore()
	client := New(WithBaseURL(s.URL), WithAPIKey(""), WithCacheStore(store))

	if _, err := client.Analyze(context.Background(), "hi"); err == nil {
		t.Fatal("no error")
	}
	if len(store.entries) != 0 {
		t.Errorf("the store holds %q after an error", store.entries)
	}
	if _, err := client.Analyze(context.Background(), "hi"); err != nil || calls.Load() != 2 {
		t.Errorf("%d requests, error %v", calls.Load(), err)
	}
}

func TestEachSegmentOfALongTextHasItsOwnKey(t *testing.T) {
	s, calls := server(t, ok)
	store := newMapStore()
	client := New(WithBaseURL(s.URL), WithAPIKey(""), WithCacheStore(store))
	text := strings.Repeat("word ", MaxTextLength/5+10)

	if _, err := client.Analyze(context.Background(), text); err != nil {
		t.Fatal(err)
	}
	if len(store.entries) != 2 || calls.Load() != 2 {
		t.Fatalf("%d entries from %d requests, want 2 and 2", len(store.entries), calls.Load())
	}
	if _, found := store.entries[CacheKey(s.URL, text)]; found {
		t.Error("the whole text has a key")
	}
	if _, err := client.Analyze(context.Background(), text); err != nil || calls.Load() != 2 {
		t.Errorf("%d requests, error %v: the segments were not read back", calls.Load(), err)
	}
}

func TestAStoreThatFailsNeverFailsACall(t *testing.T) {
	broken := errors.New("the store is down")
	s, calls := server(t, ok)
	store := newMapStore()
	store.getErr, store.setErr = broken, broken
	var errs heard
	client := New(WithBaseURL(s.URL), WithAPIKey(""), WithCacheStore(store),
		WithCacheErrorHandler(errs.handler))

	result, err := client.Analyze(context.Background(), "hi")
	if err != nil || result.Scores.Toxicity != 0.9 || calls.Load() != 1 {
		t.Fatalf("result %+v, error %v, %d requests", result, err, calls.Load())
	}
	if errs.list() != "get,set" {
		t.Errorf("heard %q, want get,set", errs.list())
	}
	for _, err := range errs.errs {
		if !errors.Is(err, broken) {
			t.Errorf("heard %v, want the store's own error", err)
		}
	}

	// Without a handler nothing is heard, and the call is as good.
	quiet := New(WithBaseURL(s.URL), WithAPIKey(""), WithCacheStore(store))
	if _, err := quiet.Analyze(context.Background(), "hi"); err != nil {
		t.Error(err)
	}
}

func TestAStoreThatPanicsNeverFailsACall(t *testing.T) {
	s, _ := server(t, ok)
	store := funcStore{
		get: func(context.Context, string) (string, bool, error) { panic("get blew up") },
		set: func(context.Context, string, string, time.Duration) error { panic("set blew up") },
	}
	var errs heard
	client := New(WithBaseURL(s.URL), WithAPIKey(""), WithCacheStore(store),
		WithCacheErrorHandler(errs.handler))

	if _, err := client.Analyze(context.Background(), "hi"); err != nil {
		t.Fatal(err)
	}
	if errs.list() != "get,set" || !strings.Contains(errs.errs[0].Error(), "get blew up") {
		t.Errorf("heard %q: %v", errs.list(), errs.errs)
	}
}

func TestAStoreThatHangsIsNotWaitedFor(t *testing.T) {
	s, _ := server(t, ok)
	release := make(chan struct{})
	t.Cleanup(func() { close(release) })
	// It ignores its context, as a careless store may.
	store := funcStore{
		get: func(context.Context, string) (string, bool, error) {
			<-release
			return okEncoded, true, nil
		},
		set: func(context.Context, string, string, time.Duration) error {
			<-release
			return nil
		},
	}
	var errs heard
	client := New(WithBaseURL(s.URL), WithAPIKey(""), WithCacheStore(store),
		WithCacheTimeout(20*time.Millisecond), WithCacheErrorHandler(errs.handler))

	started := time.Now()
	result, err := client.Analyze(context.Background(), "hi")
	if err != nil || result.Scores.Toxicity != 0.9 {
		t.Fatalf("result %+v, error %v", result, err)
	}
	if took := time.Since(started); took > 2*time.Second {
		t.Errorf("took %s", took)
	}
	if errs.list() != "get,set" {
		t.Fatalf("heard %q, want get,set", errs.list())
	}
	for _, err := range errs.errs {
		if !errors.Is(err, context.DeadlineExceeded) || !strings.Contains(err.Error(), "20ms") {
			t.Errorf("heard %v, want a timeout naming the limit", err)
		}
	}
}

func TestAStoreIsGivenTheLimitAsItsContextsDeadline(t *testing.T) {
	s, _ := server(t, ok)
	var limits []time.Duration
	note := func(ctx context.Context) {
		deadline, has := ctx.Deadline()
		if !has {
			limits = append(limits, -1)
			return
		}
		limits = append(limits, time.Until(deadline))
	}
	store := funcStore{
		get: func(ctx context.Context, _ string) (string, bool, error) {
			note(ctx)
			return "", false, nil
		},
		set: func(ctx context.Context, _, _ string, _ time.Duration) error {
			note(ctx)
			return nil
		},
	}
	for _, options := range [][]Option{{}, {WithCacheTimeout(5 * time.Second)}} {
		limits = nil
		want := DefaultCacheTimeout
		if len(options) > 0 {
			want = 5 * time.Second
		}
		client := New(append(options, WithBaseURL(s.URL), WithAPIKey(""), WithCacheStore(store))...)
		if _, err := client.Analyze(context.Background(), "hi"); err != nil {
			t.Fatal(err)
		}
		if len(limits) != 2 {
			t.Fatalf("%d store calls, want 2", len(limits))
		}
		for _, limit := range limits {
			if limit <= want-want/2 || limit > want {
				t.Errorf("the store had %s, want about %s", limit, want)
			}
		}
	}
}

func TestAHandlerThatPanicsNeverFailsACall(t *testing.T) {
	s, _ := server(t, ok)
	store := newMapStore()
	store.getErr, store.setErr = errors.New("down"), errors.New("down")
	heardOf := 0
	client := New(WithBaseURL(s.URL), WithAPIKey(""), WithCacheStore(store),
		WithCacheErrorHandler(func(CacheOperation, error) {
			heardOf++
			panic("the handler blew up")
		}))

	result, err := client.Analyze(context.Background(), "hi")
	if err != nil || result.Scores.Toxicity != 0.9 || heardOf != 2 {
		t.Errorf("result %+v, error %v, handler called %d times", result, err, heardOf)
	}
}

func TestACallerGivingUpIsNotTheStoresFailure(t *testing.T) {
	s, calls := server(t, ok)
	ctx, cancel := context.WithCancel(context.Background())
	store := funcStore{
		get: func(ctx context.Context, _ string) (string, bool, error) {
			cancel()
			<-ctx.Done()
			return "", false, ctx.Err()
		},
		set: func(context.Context, string, string, time.Duration) error { return nil },
	}
	var errs heard
	client := New(WithBaseURL(s.URL), WithAPIKey(""), WithCacheStore(store),
		WithCacheErrorHandler(errs.handler))

	if _, err := client.Analyze(ctx, "hi"); !errors.Is(err, context.Canceled) {
		t.Errorf("error %v, want the context's", err)
	}
	if errs.list() != "" || calls.Load() != 0 {
		t.Errorf("heard %q, %d requests", errs.list(), calls.Load())
	}
}

func TestACacheTimeoutThatIsNotPositivePanics(t *testing.T) {
	for _, timeout := range []time.Duration{0, -time.Second} {
		func() {
			defer func() {
				if recover() == nil {
					t.Errorf("WithCacheTimeout(%s) did not panic", timeout)
				}
			}()
			New(WithCacheTimeout(timeout))
		}()
	}
}

func TestClientModeUsesAStoreAndNeverKeepsTheKey(t *testing.T) {
	s, calls := server(t, ok)
	store := newMapStore()
	client := New(WithBaseURL(s.URL), WithPublishableKey("dtxp_app"), WithCacheStore(store))

	client.Analyze(context.Background(), "hi")
	if _, err := client.Analyze(context.Background(), "hi"); err != nil || calls.Load() != 1 {
		t.Fatalf("%d requests, error %v", calls.Load(), err)
	}
	for key, value := range store.entries {
		if strings.Contains(key+value, "dtxp_") {
			t.Errorf("the store holds the publishable key: %q = %q", key, value)
		}
	}
}

func TestAStoreIsSafeToShareBetweenGoroutines(t *testing.T) {
	s, _ := server(t, ok)
	client := New(WithBaseURL(s.URL), WithAPIKey(""), WithCacheStore(newMapStore()))
	var wait sync.WaitGroup
	for i := range 20 {
		wait.Add(1)
		go func() {
			defer wait.Done()
			if _, err := client.Analyze(context.Background(), fmt.Sprint("text ", i%4)); err != nil {
				t.Error(err)
			}
		}()
	}
	wait.Wait()
}

func TestRedisStoreReadsAndWritesThroughTheTwoFunctions(t *testing.T) {
	notFound := errors.New("redis: nil")
	kept := map[string]string{}
	var ttls []time.Duration
	var failure error
	options := RedisOptions{
		Get: func(_ context.Context, key string) (string, error) {
			if failure != nil {
				return "", failure
			}
			value, found := kept[key]
			if !found {
				return "", notFound
			}
			return value, nil
		},
		Set: func(_ context.Context, key, value string, ttl time.Duration) error {
			kept[key] = value
			ttls = append(ttls, ttl)
			return failure
		},
		NotFound: notFound,
	}
	store := NewRedisStore(options)
	ctx := context.Background()

	if value, found, err := store.Get(ctx, "k"); value != "" || found || err != nil {
		t.Errorf("a miss: %q, %v, %v", value, found, err)
	}
	if err := store.Set(ctx, "k", "v", 6*time.Hour); err != nil {
		t.Fatal(err)
	}
	if value, found, err := store.Get(ctx, "k"); value != "v" || !found || err != nil {
		t.Errorf("a hit: %q, %v, %v", value, found, err)
	}
	if len(ttls) != 1 || ttls[0] != 6*time.Hour {
		t.Errorf("kept for %v", ttls)
	}

	// Every way of saying "nothing there" is a miss, and nothing else is.
	for name, err := range map[string]error{
		"wrapped not found": fmt.Errorf("get: %w", notFound),
		"ErrCacheMiss":      ErrCacheMiss,
		"wrapped miss":      fmt.Errorf("get: %w", ErrCacheMiss),
	} {
		failure = err
		if _, found, err := store.Get(ctx, "k"); found || err != nil {
			t.Errorf("%s: found %v, error %v", name, found, err)
		}
	}
	failure = errors.New("connection refused")
	if _, found, err := store.Get(ctx, "k"); found || !errors.Is(err, failure) {
		t.Errorf("a failure: found %v, error %v", found, err)
	}
	if err := store.Set(ctx, "k", "v", time.Hour); !errors.Is(err, failure) {
		t.Errorf("a failed set: %v", err)
	}

	// Without NotFound the client's own error is a failure, which the hook then hears of.
	failure = nil
	options.NotFound = nil
	if _, _, err := NewRedisStore(options).Get(ctx, "absent"); !errors.Is(err, notFound) {
		t.Errorf("without NotFound: %v", err)
	}

	// Its own lifetime replaces the client's.
	ttls = nil
	options.TTL = 90 * time.Second
	NewRedisStore(options).Set(ctx, "k", "v", 6*time.Hour)
	if len(ttls) != 1 || ttls[0] != 90*time.Second {
		t.Errorf("kept for %v, want 90s", ttls)
	}
}

func TestRedisStoreBehindAClient(t *testing.T) {
	s, calls := server(t, ok)
	notFound := errors.New("redis: nil")
	kept := map[string]string{}
	store := NewRedisStore(RedisOptions{
		Get: func(_ context.Context, key string) (string, error) {
			if value, found := kept[key]; found {
				return value, nil
			}
			return "", notFound
		},
		Set: func(_ context.Context, key, value string, _ time.Duration) error {
			kept[key] = value
			return nil
		},
		NotFound: notFound,
	})
	var errs heard
	client := New(WithBaseURL(s.URL), WithAPIKey(""), WithCacheStore(store),
		WithCacheErrorHandler(errs.handler))

	client.Analyze(context.Background(), "hi")
	if _, err := client.Analyze(context.Background(), "hi"); err != nil || calls.Load() != 1 {
		t.Errorf("%d requests, error %v", calls.Load(), err)
	}
	if errs.list() != "" {
		t.Errorf("a miss was reported as a failure: %v", errs.errs)
	}
}

func TestRedisStoreRefusesWhatCannotWork(t *testing.T) {
	get := func(context.Context, string) (string, error) { return "", nil }
	set := func(context.Context, string, string, time.Duration) error { return nil }
	for name, options := range map[string]RedisOptions{
		"no Get":         {Set: set},
		"no Set":         {Get: get},
		"a negative TTL": {Get: get, Set: set, TTL: -time.Second},
		"a tiny TTL":     {Get: get, Set: set, TTL: 500 * time.Millisecond},
	} {
		func() {
			defer func() {
				if recover() == nil {
					t.Errorf("%s did not panic", name)
				}
			}()
			NewRedisStore(options)
		}()
	}
}
