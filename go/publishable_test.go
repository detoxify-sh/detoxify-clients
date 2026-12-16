package detoxify

import (
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func expired(w http.ResponseWriter, _ *http.Request) {
	failing(401, "publishable_key_expired")(w, nil)
}

// codeOf is the code of the *Error in err, or what err is otherwise.
func codeOf(err error) string {
	var base *Error
	if errors.As(err, &base) {
		return base.Code
	}
	return fmt.Sprint(err)
}

func analyzeWith(options ...Option) error {
	_, err := New(options...).Analyze(context.Background(), "hi")
	return err
}

func TestClientModeNeverReadsTheEnvironmentAndRefusesAnAPIKey(t *testing.T) {
	t.Setenv("DETOXIFY_API_KEY", "dtx_from_env")
	var authorization []string
	s, calls := server(t, func(w http.ResponseWriter, r *http.Request) {
		authorization = append(authorization, r.Header.Get("Authorization"))
		ok(w, r)
	})
	base := []Option{WithBaseURL(s.URL), WithMode(ModeClient), WithCache(nil)}

	if code := codeOf(analyzeWith(append(base, WithAPIKey("dtx_secret"))...)); code != "invalid_configuration" {
		t.Errorf("an API key in client mode: %s", code)
	}
	if calls.Load() != 0 {
		t.Fatalf("%d requests were sent with a refused setup", calls.Load())
	}

	if err := analyzeWith(append(base, WithPublishableKey("dtxp_app"))...); err != nil {
		t.Fatal(err)
	}
	if err := analyzeWith(base...); err != nil {
		t.Fatal(err)
	}
	// An empty key is no key, as with WithAPIKey.
	if err := analyzeWith(append(base, WithAPIKey(""), WithPublishableKey(""))...); err != nil {
		t.Fatal(err)
	}
	if want := "Bearer dtxp_app||"; strings.Join(authorization, "|") != want {
		t.Errorf("authorization %q, want %q", authorization, want)
	}
}

func TestAPublishableKeyMeansClientMode(t *testing.T) {
	t.Setenv("DETOXIFY_API_KEY", "dtx_from_env")
	device, err := NewDeviceKey()
	if err != nil {
		t.Fatal(err)
	}
	fetch := func(context.Context) (string, error) { return "dtxp_fetched", nil }
	for name, given := range map[string]struct {
		options []Option
		want    string
	}{
		"a key":        {[]Option{WithPublishableKey("dtxp_app")}, "Bearer dtxp_app"},
		"a function":   {[]Option{WithPublishableKeyFunc(fetch)}, "Bearer dtxp_fetched"},
		"a device key": {[]Option{WithDeviceKey(device)}, ""},
	} {
		t.Run(name, func(t *testing.T) {
			var authorization string
			s, calls := server(t, func(w http.ResponseWriter, r *http.Request) {
				authorization = r.Header.Get("Authorization")
				ok(w, r)
			})
			client := New(append([]Option{WithBaseURL(s.URL), WithCache(nil)}, given.options...)...)
			if _, err := client.Analyze(context.Background(), "hi"); err != nil {
				t.Fatal(err)
			}
			// The environment's API key was not read: the credential is the publishable key or none.
			if calls.Load() != 1 || authorization != given.want {
				t.Errorf("%d requests, authorization %q, want %q", calls.Load(), authorization, given.want)
			}
			if _, err := client.CreatePublishableKey(context.Background(), PublishableKeyParams{}); codeOf(err) != "invalid_configuration" {
				t.Errorf("minting: %v, want invalid_configuration as in client mode", err)
			}
		})
	}
}

func TestSetupsTheClientRefuses(t *testing.T) {
	device, err := NewDeviceKey()
	if err != nil {
		t.Fatal(err)
	}
	fetch := func(context.Context) (string, error) { return "dtxp_k", nil }
	for name, options := range map[string][]Option{
		"an unknown mode":                    {WithMode("browser")},
		"a publishable key as the API key":   {WithAPIKey("dtxp_secret_value")},
		"a publishable key in server mode":   {WithMode(ModeServer), WithAPIKey("dtx_k"), WithPublishableKey("dtxp_secret_value")},
		"a key function in server mode":      {WithMode(ModeServer), WithAPIKey("dtx_k"), WithPublishableKeyFunc(fetch)},
		"a device key in server mode":        {WithMode(ModeServer), WithAPIKey("dtx_k"), WithDeviceKey(device)},
		"server mode said after a good key":  {WithPublishableKey("dtxp_secret_value"), WithMode(ModeServer)},
		"an API key in client mode":          {WithMode(ModeClient), WithAPIKey("dtx_secret_value")},
		"an API key as the publishable key":  {WithMode(ModeClient), WithPublishableKey("dtx_secret_value")},
		"client mode asked for after a key":  {WithAPIKey("dtx_secret_value"), WithMode(ModeClient)},
		"an API key beside a key, no mode":   {WithAPIKey("dtx_secret_value"), WithPublishableKey("dtxp_k")},
		"an API key and a function, no mode": {WithAPIKey("dtx_secret_value"), WithPublishableKeyFunc(fetch)},
		"an API key beside a key function":   {WithMode(ModeClient), WithAPIKey("dtx_secret_value"), WithPublishableKeyFunc(fetch)},
		"an API key beside a good key":       {WithMode(ModeClient), WithAPIKey("dtx_secret_value"), WithPublishableKey("dtxp_k")},
		"an API key under a later good key":  {WithMode(ModeClient), WithPublishableKey("dtx_secret_value"), WithPublishableKeyFunc(fetch)},
	} {
		t.Run(name, func(t *testing.T) {
			s, calls := server(t, ok)
			client := New(append([]Option{WithBaseURL(s.URL)}, options...)...)

			_, err := client.Analyze(context.Background(), "hi")
			var base *Error
			if !errors.As(err, &base) || base.Code != "invalid_configuration" || base.Status != 0 {
				t.Fatalf("%T %v, want an *Error with invalid_configuration", err, err)
			}
			if _, isPlain := err.(*Error); !isPlain {
				t.Errorf("%T, want a plain *Error and no other kind", err)
			}
			for _, form := range []string{err.Error(), fmt.Sprintf("%+v", err), fmt.Sprintf("%#v", err)} {
				if strings.Contains(form, "secret_value") {
					t.Errorf("the error holds the key it refused: %s", form)
				}
			}
			if _, err := client.AnalyzeSegments(context.Background(), "hi"); codeOf(err) != "invalid_configuration" {
				t.Errorf("AnalyzeSegments: %v", err)
			}
			if _, err := client.CreatePublishableKey(context.Background(), PublishableKeyParams{}); codeOf(err) != "invalid_configuration" {
				t.Errorf("CreatePublishableKey: %v", err)
			}
			if calls.Load() != 0 {
				t.Errorf("%d requests were sent", calls.Load())
			}
		})
	}
}

func TestAnAPIKeyFromTheEnvironmentThatIsAPublishableKeyIsRefused(t *testing.T) {
	t.Setenv("DETOXIFY_API_KEY", "dtxp_misplaced")
	if code := codeOf(analyzeWith()); code != "invalid_configuration" {
		t.Error(code)
	}
}

func TestAKeyIsFetchedOnceForCallsMadeTogetherAndKept(t *testing.T) {
	var seen sync.Map
	s, calls := server(t, func(w http.ResponseWriter, r *http.Request) {
		seen.Store(r.Header.Get("Authorization"), true)
		ok(w, r)
	})
	var fetches atomic.Int32
	client := New(WithBaseURL(s.URL), WithMode(ModeClient), WithCache(nil),
		WithPublishableKeyFunc(func(context.Context) (string, error) {
			n := fetches.Add(1)
			time.Sleep(20 * time.Millisecond)
			return fmt.Sprintf("dtxp_%d", n), nil
		}))

	var together sync.WaitGroup
	for _, text := range []string{"a", "b", "c"} {
		together.Go(func() {
			if _, err := client.Analyze(context.Background(), text); err != nil {
				t.Error(err)
			}
		})
	}
	together.Wait()
	if _, err := client.Analyze(context.Background(), "d"); err != nil {
		t.Fatal(err)
	}

	if fetches.Load() != 1 || calls.Load() != 4 {
		t.Errorf("%d fetches for %d requests, want 1 for 4", fetches.Load(), calls.Load())
	}
	seen.Range(func(authorization, _ any) bool {
		if authorization != "Bearer dtxp_1" {
			t.Errorf("authorization %q", authorization)
		}
		return true
	})
}

func TestAnExpiredKeyIsReplacedOnceForCallsThatFindItExpiredTogether(t *testing.T) {
	// The first key is refused only once all three calls have sent it, so each finds it
	// expired.
	var arrived sync.WaitGroup
	arrived.Add(3)
	s, _ := server(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") == "Bearer dtxp_1" {
			arrived.Done()
			arrived.Wait()
			expired(w, r)
			return
		}
		ok(w, r)
	})
	var fetches atomic.Int32
	var waits atomic.Int32
	client := New(WithBaseURL(s.URL), WithMode(ModeClient), WithCache(nil),
		withSleep(func(context.Context, time.Duration) error {
			waits.Add(1)
			return nil
		}),
		WithPublishableKeyFunc(func(context.Context) (string, error) {
			return fmt.Sprintf("dtxp_%d", fetches.Add(1)), nil
		}))

	var together sync.WaitGroup
	for _, text := range []string{"a", "b", "c"} {
		together.Go(func() {
			if _, err := client.Analyze(context.Background(), text); err != nil {
				t.Error(err)
			}
		})
	}
	together.Wait()

	if fetches.Load() != 2 || waits.Load() != 0 {
		t.Errorf("%d fetches and %d waits, want 2 and 0", fetches.Load(), waits.Load())
	}
}

func TestAKeyGivenIsUsedUntilItExpiresAndThenTheFunctionIsAsked(t *testing.T) {
	var authorization []string
	s, _ := server(t, func(w http.ResponseWriter, r *http.Request) {
		authorization = append(authorization, r.Header.Get("Authorization"))
		if r.Header.Get("Authorization") == "Bearer dtxp_first" {
			expired(w, r)
			return
		}
		ok(w, r)
	})
	err := analyzeWith(WithBaseURL(s.URL), WithMode(ModeClient), WithPublishableKey("dtxp_first"),
		WithPublishableKeyFunc(func(context.Context) (string, error) { return "dtxp_next", nil }))

	if want := "Bearer dtxp_first|Bearer dtxp_next"; err != nil || strings.Join(authorization, "|") != want {
		t.Errorf("authorization %q, error %v", authorization, err)
	}
}

func TestAnAPIKeyTheKeyFunctionReturnsIsRefusedAndNotSent(t *testing.T) {
	for name, key := range map[string]string{"an API key": "dtx_leaked_from_the_server", "no key": ""} {
		t.Run(name, func(t *testing.T) {
			s, calls := server(t, ok)
			err := analyzeWith(WithBaseURL(s.URL), WithMode(ModeClient),
				WithPublishableKeyFunc(func(context.Context) (string, error) { return key, nil }))

			if codeOf(err) != "invalid_configuration" || strings.Contains(fmt.Sprintf("%v %#v", err, err), "leaked") {
				t.Errorf("%#v", err)
			}
			if calls.Load() != 0 {
				t.Errorf("%d requests were sent", calls.Load())
			}
		})
	}
}

func TestWhatTheKeyFunctionReturnsIsPassedOnAndItIsAskedAgainNextTime(t *testing.T) {
	s, _ := server(t, ok)
	refused := errors.New("your server said no")
	fail := true
	client := New(WithBaseURL(s.URL), WithMode(ModeClient),
		WithPublishableKeyFunc(func(context.Context) (string, error) {
			if fail {
				return "", refused
			}
			return "dtxp_ok", nil
		}))

	if _, err := client.Analyze(context.Background(), "hi"); err != refused {
		t.Fatalf("%v, want the function's own error", err)
	}
	fail = false
	if _, err := client.Analyze(context.Background(), "hi"); err != nil {
		t.Fatal(err)
	}
}

func TestACallWaitingOnAnothersFetchKeepsItsOwnContext(t *testing.T) {
	s, _ := server(t, ok)
	started := make(chan struct{})
	var fetches atomic.Int32
	client := New(WithBaseURL(s.URL), WithMode(ModeClient), WithCache(nil),
		WithPublishableKeyFunc(func(ctx context.Context) (string, error) {
			if fetches.Add(1) == 1 {
				close(started)
				<-ctx.Done()
				return "", ctx.Err()
			}
			return "dtxp_second", nil
		}))

	// The first call's fetch hangs until that call is cancelled. The second call, waiting on
	// it, must not fail with the first one's cancellation: it fetches for itself.
	first, cancel := context.WithCancel(context.Background())
	firstDone := make(chan error, 1)
	go func() {
		_, err := client.Analyze(first, "a")
		firstDone <- err
	}()
	<-started
	secondDone := make(chan error, 1)
	go func() {
		_, err := client.Analyze(context.Background(), "b")
		secondDone <- err
	}()
	// Long enough for the second call to be waiting; the outcome is the same if it is not.
	time.Sleep(20 * time.Millisecond)
	cancel()

	if err := <-firstDone; !errors.Is(err, context.Canceled) {
		t.Errorf("the cancelled call: %v", err)
	}
	if err := <-secondDone; err != nil {
		t.Errorf("the other call: %v", err)
	}
}

func TestACallWaitingOnAFetchStopsWhenItsContextIsDone(t *testing.T) {
	s, _ := server(t, ok)
	started, release := make(chan struct{}), make(chan struct{})
	client := New(WithBaseURL(s.URL), WithMode(ModeClient), WithCache(nil),
		WithPublishableKeyFunc(func(context.Context) (string, error) {
			close(started)
			<-release
			return "dtxp_k", nil
		}))
	leader := make(chan error, 1)
	go func() {
		_, err := client.Analyze(context.Background(), "a")
		leader <- err
	}()
	<-started

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Millisecond)
	defer cancel()
	if _, err := client.Analyze(ctx, "b"); !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("%v, want the waiting call's own deadline", err)
	}
	close(release)
	if err := <-leader; err != nil {
		t.Error(err)
	}
}

func TestAnExpiredFixedKeyIsAnAuthenticationError(t *testing.T) {
	s, calls := server(t, expired)
	err := analyzeWith(WithBaseURL(s.URL), WithMode(ModeClient), WithPublishableKey("dtxp_fixed"))

	var authentication *AuthenticationError
	if !errors.As(err, &authentication) || authentication.Code != "publishable_key_expired" || calls.Load() != 1 {
		t.Errorf("%T %v after %d requests", err, err, calls.Load())
	}
}

func TestAKeyThatMayNotBeUsedThisWayIsAPermissionDeniedError(t *testing.T) {
	s, _ := server(t, failing(403, "key_not_allowed"))
	err := analyzeWith(WithBaseURL(s.URL), WithMode(ModeClient), WithPublishableKey("dtxp_k"))

	var denied *PermissionDeniedError
	var base *Error
	if !errors.As(err, &denied) || !errors.As(err, &base) || denied.Status != 403 {
		t.Errorf("%T %v", err, err)
	}
}

func TestMintingSendsOnlyWhatWasAskedFor(t *testing.T) {
	var bodies []string
	s, _ := server(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		bodies = append(bodies, r.URL.Path+" "+r.Header.Get("Authorization")+" "+string(body))
		io.WriteString(w, `{"id":"pk_1","publishable_key":"dtxp_minted","expires_at":"2030-01-01T00:10:00.000Z",`+
			`"allowed_origins":["https://app.example.com"],"device_key":null,"max_units":200,"label":null}`)
	})
	client := New(WithBaseURL(s.URL), WithAPIKey("dtx_k"))

	key, err := client.CreatePublishableKey(context.Background(), PublishableKeyParams{
		ExpiresIn:      10 * time.Minute,
		AllowedOrigins: []string{"https://app.example.com"},
		MaxUnits:       200,
	})
	if err != nil {
		t.Fatal(err)
	}
	if key.ID != "pk_1" || key.Key != "dtxp_minted" || key.ExpiresAt != "2030-01-01T00:10:00.000Z" ||
		len(key.AllowedOrigins) != 1 || key.DeviceKey != "" || key.MaxUnits != 200 || key.Label != "" {
		t.Errorf("%+v", key)
	}
	// A time under a second is rounded up and sent, not dropped; and a mint is never cached.
	client.CreatePublishableKey(context.Background(), PublishableKeyParams{ExpiresIn: time.Millisecond})
	client.CreatePublishableKey(context.Background(), PublishableKeyParams{})

	want := []string{
		`/v1/publishable-keys Bearer dtx_k {"allowed_origins":["https://app.example.com"],"expires_in":600,"max_units":200}`,
		`/v1/publishable-keys Bearer dtx_k {"expires_in":1}`,
		`/v1/publishable-keys Bearer dtx_k {}`,
	}
	if strings.Join(bodies, "\n") != strings.Join(want, "\n") {
		t.Errorf("sent\n%s\nwant\n%s", strings.Join(bodies, "\n"), strings.Join(want, "\n"))
	}
}

func TestADeviceKeyHasAThumbprintThatSurvivesBeingKept(t *testing.T) {
	device, err := NewDeviceKey()
	if err != nil {
		t.Fatal(err)
	}
	restored, err := DeviceKeyFrom(device.Signer())
	if err != nil {
		t.Fatal(err)
	}
	other, _ := NewDeviceKey()

	if !regexp.MustCompile(`^[A-Za-z0-9_-]{43}$`).MatchString(device.Thumbprint()) {
		t.Errorf("thumbprint %q", device.Thumbprint())
	}
	if restored.Thumbprint() != device.Thumbprint() || other.Thumbprint() == device.Thumbprint() {
		t.Error("the thumbprint does not follow the key")
	}
}

func TestTheThumbprintIsRFC7638s(t *testing.T) {
	// A fixed key, so the coordinates' encoding and the members' order are pinned: the
	// private key 1 has the curve's base point as its public key.
	private, err := ecdsa.ParseRawPrivateKey(elliptic.P256(), append(make([]byte, 31), 1))
	if err != nil {
		t.Fatal(err)
	}
	device, err := DeviceKeyFrom(private)
	if err != nil {
		t.Fatal(err)
	}
	x := "axfR8uEsQkf4vOblY6RA8ncDfYEt6zOg9KE5RdiYwpY"
	y := "T-NC4v4af5uO5-tKfA-eFivOM1drMV7Oy7ZAaDe_UfU"
	sum := sha256.Sum256([]byte(`{"crv":"P-256","kty":"EC","x":"` + x + `","y":"` + y + `"}`))
	if want := base64.RawURLEncoding.EncodeToString(sum[:]); device.x != x || device.y != y || device.Thumbprint() != want {
		t.Errorf("x %s, y %s, thumbprint %s", device.x, device.y, device.Thumbprint())
	}
}

func TestADeviceKeyMustBeAP256SigningKey(t *testing.T) {
	other, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := DeviceKeyFrom(other); err == nil || !strings.Contains(err.Error(), "P-256") {
		t.Errorf("a P-384 key: %v", err)
	}
	if _, err := DeviceKeyFrom(nil); err == nil {
		t.Error("no signer was accepted")
	}
}

func TestADeviceKeySignsNothingWithoutAPublishableKey(t *testing.T) {
	device, _ := NewDeviceKey()
	var proofs []string
	s, _ := server(t, func(w http.ResponseWriter, r *http.Request) {
		proofs = append(proofs, r.Header.Get("DPoP"))
		ok(w, r)
	})
	if err := analyzeWith(WithBaseURL(s.URL), WithMode(ModeClient), WithDeviceKey(device)); err != nil {
		t.Fatal(err)
	}
	if len(proofs) != 1 || proofs[0] != "" {
		t.Errorf("DPoP %q", proofs)
	}
}

func TestEachRequestCarriesAProofTheDeviceKeySigned(t *testing.T) {
	device, _ := NewDeviceKey()
	var proofs []string
	s, _ := server(t, func(w http.ResponseWriter, r *http.Request) {
		proofs = append(proofs, r.Header.Get("DPoP"))
		ok(w, r)
	})
	at := time.Unix(1_800_000_000, 0)
	err := analyzeWith(WithBaseURL(s.URL+"/base?ignored=1"), WithMode(ModeClient), withNow(func() time.Time { return at }),
		WithPublishableKey("dtxp_k"), WithDeviceKey(device))
	if err != nil || len(proofs) != 1 {
		t.Fatalf("%d proofs, error %v", len(proofs), err)
	}

	parts := strings.Split(proofs[0], ".")
	if len(parts) != 3 {
		t.Fatalf("proof %q", proofs[0])
	}
	var header struct {
		Typ, Alg string
		JWK      map[string]string
	}
	var payload struct {
		JTI, HTM, HTU, ATH string
		IAT                int64
	}
	for i, into := range []any{&header, &payload} {
		raw, err := base64.RawURLEncoding.DecodeString(parts[i])
		if err != nil || json.Unmarshal(raw, into) != nil {
			t.Fatalf("part %d is not base64url JSON: %q", i, parts[i])
		}
	}
	keyHash := sha256.Sum256([]byte("dtxp_k"))
	if header.Typ != "dpop+jwt" || header.Alg != "ES256" || len(header.JWK) != 4 ||
		header.JWK["kty"] != "EC" || header.JWK["crv"] != "P-256" ||
		header.JWK["x"] != device.x || header.JWK["y"] != device.y {
		t.Errorf("header %+v", header)
	}
	// The base address here ends in a query only to show that the proof leaves it out.
	if payload.HTM != "POST" || !strings.HasPrefix(payload.HTU, s.URL+"/base") || strings.Contains(payload.HTU, "?") ||
		payload.IAT != at.Unix() || payload.ATH != base64.RawURLEncoding.EncodeToString(keyHash[:]) ||
		len(payload.JTI) != 22 {
		t.Errorf("payload %+v", payload)
	}
	// The signature is r then s, 32 bytes each, not ASN.1 DER.
	signature, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil || len(signature) != 64 {
		t.Fatalf("signature of %d bytes, error %v", len(signature), err)
	}
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	r, sValue := new(big.Int).SetBytes(signature[:32]), new(big.Int).SetBytes(signature[32:])
	if !ecdsa.Verify(device.Signer().Public().(*ecdsa.PublicKey), digest[:], r, sValue) {
		t.Error("the signature does not verify")
	}
}

// A signer as a key store or hardware module would be: it signs, and is not an
// *ecdsa.PrivateKey.
type storedKey struct {
	private *ecdsa.PrivateKey
	fail    error
}

func (k storedKey) Public() crypto.PublicKey { return k.private.Public() }

func (k storedKey) Sign(random io.Reader, digest []byte, options crypto.SignerOpts) ([]byte, error) {
	if k.fail != nil {
		return nil, k.fail
	}
	return k.private.Sign(random, digest, options)
}

func TestADeviceKeyCanBeAnySigner(t *testing.T) {
	private, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	locked := errors.New("the key store is locked")
	s, calls := server(t, ok)

	for name, wanted := range map[string]error{"signs": nil, "fails": locked} {
		t.Run(name, func(t *testing.T) {
			device, err := DeviceKeyFrom(storedKey{private, wanted})
			if err != nil {
				t.Fatal(err)
			}
			before := calls.Load()
			err = analyzeWith(WithBaseURL(s.URL), WithMode(ModeClient), WithCache(nil),
				WithPublishableKey("dtxp_k"), WithDeviceKey(device))
			if !errors.Is(err, wanted) {
				t.Errorf("%v, want %v", err, wanted)
			}
			// A request that could not be signed is not sent without its proof.
			if sent := calls.Load() - before; (wanted == nil) != (sent == 1) {
				t.Errorf("%d requests", sent)
			}
		})
	}
}
