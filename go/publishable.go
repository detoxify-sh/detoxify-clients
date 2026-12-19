package detoxify

import (
	"context"
	"encoding/json"
	"errors"
	"math"
	"net/http"
	"strings"
	"time"
)

const (
	apiKeyPrefix         = "dtx_"
	publishableKeyPrefix = "dtxp_"
)

// Mode is where the client runs.
type Mode string

const (
	// ModeServer is on your server, with your API key. It is the default unless a publishable
	// key is given (see WithMode).
	ModeServer Mode = "server"
	// ModeClient is for an app on someone's device (a desktop or mobile app, a command-line
	// tool you hand out), where an API key must never be: the credential is a publishable key
	// your server minted.
	ModeClient Mode = "client"
)

// PublishableKeyFunc is how a client in client mode gets a publishable key: usually a
// request to a route on your own server that calls CreatePublishableKey. It is called before
// the first request that needs a key, and again when the API says the key has expired. Calls
// in flight together share one call of it, made with the context of the first; an error it
// returns is the call's error, unchanged, and is not remembered.
type PublishableKeyFunc func(ctx context.Context) (string, error)

// WithMode sets where the client runs: ModeServer or ModeClient. Without it, a client given
// a publishable key (WithPublishableKey, WithPublishableKeyFunc) or a device key
// (WithDeviceKey) is in client mode, and any other is in server mode; the option is there to
// say otherwise.
//
// In client mode the client never reads DETOXIFY_API_KEY, refuses an API key wherever one is
// given to it, and cannot mint publishable keys. In server mode it refuses a publishable key.
// Either mistake is an *Error with the code "invalid_configuration", returned by every call
// before anything is sent.
func WithMode(mode Mode) Option {
	return func(s *settings) { s.mode = mode }
}

// WithPublishableKey sets the publishable key (dtxp_…) a client in client mode calls with.
// Once it expires, calls fail with an *AuthenticationError (publishable_key_expired) unless
// WithPublishableKeyFunc says how to get another. An empty key is no key; with neither
// option calls are anonymous.
func WithPublishableKey(key string) Option {
	return func(s *settings) { s.publishableKey = key }
}

// WithPublishableKeyFunc sets how a client in client mode fetches its publishable key, and
// with it the client replaces an expired key by itself. See PublishableKeyFunc.
func WithPublishableKeyFunc(fetch PublishableKeyFunc) Option {
	return func(s *settings) { s.keyFunc = fetch }
}

// WithDeviceKey sets, in client mode, the device key the publishable key is locked to. Each
// request made with a publishable key is then signed with it.
func WithDeviceKey(key *DeviceKey) Option {
	return func(s *settings) { s.deviceKey = key }
}

// PublishableKeyParams is what CreatePublishableKey may be asked for. Every field is
// optional, and one left at its zero value is not sent.
type PublishableKeyParams struct {
	// ExpiresIn is how long the key works, from a minute to a day, in whole seconds. The
	// default is an hour.
	ExpiresIn time.Duration
	// AllowedOrigins are the origins the key may be used from, such as
	// "https://app.example.com" or "https://*.example.com". Browsers enforce this; a program
	// can send any origin, so also keep the key short-lived or capped.
	AllowedOrigins []string
	// DeviceKey locks the key to one device: the Thumbprint of the DeviceKey it made.
	DeviceKey string
	// MaxUnits is the most units the key may use in its life.
	MaxUnits int
	// Label is your own name for whoever the key is for, shown beside its usage. No personal
	// data.
	Label string
}

// PublishableKey is a publishable key, as CreatePublishableKey returns it. Where the API
// said null (a lock that was not asked for) the field is its zero value.
type PublishableKey struct {
	// ID is the key's id, which its usage is listed under. It is not a credential.
	ID string
	// Key is the key itself (dtxp_…): what you send to the app.
	Key string
	// ExpiresAt is when it stops working, in ISO 8601 (time.RFC3339 parses it).
	ExpiresAt      string
	AllowedOrigins []string
	DeviceKey      string
	MaxUnits       int
	Label          string
}

// CreatePublishableKey mints, in server mode, a publishable key for a browser or a device to
// call the API with, so that your API key never leaves your server. Send its Key to the
// client. The calls made with it count against your account exactly as your own do. Minting
// is free; it is retried like Analyze and never cached. Errors and ctx are as for Analyze.
func (c *Client) CreatePublishableKey(
	ctx context.Context, params PublishableKeyParams,
) (*PublishableKey, error) {
	switch {
	case c.configErr != nil:
		return nil, c.configErr
	case c.mode != ModeServer:
		return nil, configurationError(
			"A client in client mode cannot mint publishable keys: do it on your server.")
	case c.apiKey == "":
		return nil, configurationError("Minting a publishable key needs your API key.")
	}

	fields := map[string]any{}
	if params.ExpiresIn != 0 {
		// Rounded up, so that a time under a second is sent, and refused by the API, instead of
		// silently becoming the default.
		fields["expires_in"] = int64(math.Ceil(params.ExpiresIn.Seconds()))
	}
	if params.AllowedOrigins != nil {
		fields["allowed_origins"] = params.AllowedOrigins
	}
	if params.DeviceKey != "" {
		fields["device_key"] = params.DeviceKey
	}
	if params.MaxUnits != 0 {
		fields["max_units"] = params.MaxUnits
	}
	if params.Label != "" {
		fields["label"] = params.Label
	}
	body, err := json.Marshal(fields)
	if err != nil {
		return nil, err
	}
	return call(ctx, c,
		apiRequest{method: http.MethodPost, path: "/v1/publishable-keys", body: body, ok: http.StatusOK},
		readPublishableKey)
}

// readPublishableKey decodes a mint's 200, or returns nil if it lacks any field the contract
// promises. An optional field of the wrong type reads as not set, rather than failing a key
// that was minted.
func readPublishableKey(raw []byte) *PublishableKey {
	var fields map[string]json.RawMessage
	if json.Unmarshal(raw, &fields) != nil {
		return nil
	}
	var id, key, expiresAt *string
	if json.Unmarshal(fields["id"], &id) != nil || id == nil ||
		json.Unmarshal(fields["publishable_key"], &key) != nil || key == nil ||
		json.Unmarshal(fields["expires_at"], &expiresAt) != nil || expiresAt == nil {
		return nil
	}
	result := &PublishableKey{ID: *id, Key: *key, ExpiresAt: *expiresAt}
	if json.Unmarshal(fields["allowed_origins"], &result.AllowedOrigins) != nil {
		result.AllowedOrigins = nil
	}
	if json.Unmarshal(fields["device_key"], &result.DeviceKey) != nil {
		result.DeviceKey = ""
	}
	if json.Unmarshal(fields["max_units"], &result.MaxUnits) != nil {
		result.MaxUnits = 0
	}
	if json.Unmarshal(fields["label"], &result.Label) != nil {
		result.Label = ""
	}
	return result
}

// checkPublishableKey returns why a key, as given or fetched, cannot be a publishable key.
func checkPublishableKey(key string) error {
	if key == "" {
		return configurationError("The publishable key function returned no key.")
	}
	if strings.HasPrefix(key, apiKeyPrefix) {
		return configurationError(
			"That is an API key, not a publishable key. An API key must never reach an app on a " +
				"device: have your server mint a publishable key (CreatePublishableKey) and send that.")
	}
	return nil
}

// credential returns the key to send: the API key, or the publishable key, fetched if there
// is none yet. Empty means the call is anonymous.
func (c *Client) credential(ctx context.Context) (string, error) {
	if c.mode == ModeServer {
		return c.apiKey, nil
	}
	return c.currentKey(ctx, "")
}

// replaceKey fetches a key to replace stale, unless a call in flight beside this one already
// has.
func (c *Client) replaceKey(ctx context.Context, stale string) error {
	_, err := c.currentKey(ctx, stale)
	return err
}

// One call of the key function, and what it returned for the calls waiting on it.
type keyFetch struct {
	done chan struct{}
	// The context the function was called with: the first caller's.
	ctx context.Context
	key string
	err error
}

var errKeyFuncPanicked = errors.New("detoxify: the publishable key function panicked")

// currentKey returns the publishable key in use, after dropping it if it is stale, and
// fetching one if there is then none and there is a function to fetch with. Calls in flight
// together share one fetch.
func (c *Client) currentKey(ctx context.Context, stale string) (string, error) {
	for {
		c.keyMu.Lock()
		if stale != "" && c.publishableKey == stale {
			c.publishableKey = ""
		}
		if c.publishableKey != "" || c.keyFunc == nil {
			key := c.publishableKey
			c.keyMu.Unlock()
			return key, nil
		}

		fetch := c.keyFetch
		if fetch == nil {
			fetch = &keyFetch{done: make(chan struct{}), ctx: ctx, err: errKeyFuncPanicked}
			c.keyFetch = fetch
			c.keyMu.Unlock()
			c.fetchKey(fetch)
			return fetch.key, fetch.err
		}
		c.keyMu.Unlock()

		select {
		case <-fetch.done:
		case <-ctx.Done():
			return "", ctx.Err()
		}
		// The fetch ran under another call's context. If that call was cancelled, its failure
		// is not this one's: go round again and fetch for ourselves.
		if fetch.err != nil && fetch.ctx.Err() != nil && ctx.Err() == nil {
			continue
		}
		return fetch.key, fetch.err
	}
}

// fetchKey calls the key function for fetch and keeps a good key. Whatever happens, even a
// panic in the function, the calls waiting are released and the fetch is forgotten, so a
// failure is not remembered: the next call asks again.
func (c *Client) fetchKey(fetch *keyFetch) {
	defer func() {
		c.keyMu.Lock()
		if fetch.err == nil {
			c.publishableKey = fetch.key
		}
		c.keyFetch = nil
		c.keyMu.Unlock()
		close(fetch.done)
	}()
	key, err := c.keyFunc(fetch.ctx)
	if err == nil {
		err = checkPublishableKey(key)
	}
	if err != nil {
		key = ""
	}
	fetch.key, fetch.err = key, err
}
