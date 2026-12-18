package detoxify

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
)

// A CacheStore is somewhere to keep results other than this process's memory: Redis, a
// database table, anything that can keep a string under a key for a while. Give one with
// WithCacheStore and every process that shares it shares the results. NewRedisStore and
// NewSQLStore make one from a connection you already have.
//
// A store never fails a call: a Get that fails or is slow is a miss, and a Set that fails or
// is slow is dropped (see WithCacheTimeout and WithCacheErrorHandler). It must be safe for
// concurrent use, as a Client is.
type CacheStore interface {
	// Get returns the string kept under key. found is false when there is none, which is not
	// an error.
	Get(ctx context.Context, key string) (value string, found bool, err error)
	// Set keeps value under key for ttl.
	Set(ctx context.Context, key, value string, ttl time.Duration) error
}

// A CacheOperation is which operation of a store failed.
type CacheOperation string

// The operations of a store.
const (
	CacheGet CacheOperation = "get"
	CacheSet CacheOperation = "set"
)

// CacheKeyPrefix starts every key a client keeps a result under.
const CacheKeyPrefix = "detoxify:v1:"

// ModelCacheKeyPrefix starts the key of a result of a call that named a model.
const ModelCacheKeyPrefix = "detoxify:v3:"

// DefaultCacheTimeout is how long one Get or Set of a store may take.
const DefaultCacheTimeout = 250 * time.Millisecond

// WithCacheStore keeps results in store, in place of memory, so every process that shares
// the store shares them. Each is kept six hours from when it was fetched. The later of
// WithCache and WithCacheStore decides; WithCacheStore(nil) is the memory cache again.
func WithCacheStore(store CacheStore) Option {
	return func(s *settings) { s.store = store }
}

// WithCacheTimeout sets how long one Get or Set of the store may take. The default is 250
// milliseconds. The store's context ends then, and the client stops waiting then whether or
// not the store heeds its context.
func WithCacheTimeout(timeout time.Duration) Option {
	return func(s *settings) { s.cacheTimeout = timeout }
}

// WithCacheErrorHandler sets a function that hears of each Get or Set of the store that
// failed or took too long. Nothing is logged otherwise, and the call goes on either way. It
// may be called from several goroutines at once.
func WithCacheErrorHandler(handler func(operation CacheOperation, err error)) Option {
	return func(s *settings) { s.onCacheError = handler }
}

// CacheKey is the key a result is kept under: a hash of the address and the text, never the
// text itself, so a store holds nothing a person wrote. It is the same in every Detoxify
// client, so clients in different languages share one store.
func CacheKey(baseURL, text string) string {
	sum := sha256.Sum256([]byte(strings.TrimRight(baseURL, "/") + "\n" + text))
	return CacheKeyPrefix + hex.EncodeToString(sum[:])
}

// ModelCacheKey is the key a result of a call that named a model is kept under, the same in
// every Detoxify client as CacheKey is. With no model ("") it is CacheKey, which is what the
// key was before there were models to name, so results kept then are still found. A named
// model has a prefix and a hash of its own, so its results are never read as another's.
func ModelCacheKey(baseURL, model, text string) string {
	if model == "" {
		return CacheKey(baseURL, text)
	}
	sum := sha256.Sum256([]byte(strings.TrimRight(baseURL, "/") + "\n" + model + "\n" + text))
	return ModelCacheKeyPrefix + hex.EncodeToString(sum[:])
}

// encodeResult is a result as a store keeps it: the API's own JSON, with the scores the
// result has in the API's order, and nothing else.
func encodeResult(result *AnalyzeResult) (string, error) {
	raw, err := json.Marshal(result)
	return string(raw), err
}

// fromStore reads the store. Anything but a valid result is a miss.
func (c *Client) fromStore(ctx context.Context, key string) *AnalyzeResult {
	type answer struct {
		value string
		found bool
	}
	got, ok := storeCall(ctx, c, CacheGet, func(ctx context.Context) (answer, error) {
		value, found, err := c.store.Get(ctx, key)
		return answer{value, found}, err
	})
	if !ok || !got.found {
		return nil
	}
	// The checks made on a response: a value another version or another program wrote is a
	// miss, and the fresh result then replaces it.
	return readResult([]byte(got.value))
}

// toStore keeps a result. It is waited for, up to the limit, so the result is kept by the
// time the caller has it.
func (c *Client) toStore(ctx context.Context, key string, result *AnalyzeResult) {
	storeCall(ctx, c, CacheSet, func(ctx context.Context) (struct{}, error) {
		value, err := encodeResult(result)
		if err != nil {
			return struct{}{}, err
		}
		return struct{}{}, c.store.Set(ctx, key, value, DefaultCacheMaxAge)
	})
}

type storeAnswer[T any] struct {
	value T
	err   error
}

// storeCall makes one read or write of the store, which may fail, panic or never answer.
// None of those may fail the call it is part of: each is reported and answers false.
//
// The store runs on a goroutine of its own because a context only asks: a store that
// ignores it would otherwise hold the caller for as long as it liked. Such a goroutine is
// left to finish by itself, and its answer is dropped.
func storeCall[T any](
	ctx context.Context, c *Client, operation CacheOperation,
	run func(context.Context) (T, error),
) (T, bool) {
	limited, cancel := context.WithTimeout(ctx, c.cacheTimeout)
	defer cancel()

	done := make(chan storeAnswer[T], 1) // room for an answer nobody is waiting for any more
	go func() {
		defer func() {
			if recovered := recover(); recovered != nil {
				done <- storeAnswer[T]{
					err: fmt.Errorf("detoxify: the cache store panicked: %v", recovered),
				}
			}
		}()
		value, err := run(limited)
		done <- storeAnswer[T]{value, err}
	}()

	var answer storeAnswer[T]
	select {
	case answer = <-done:
	case <-limited.Done():
		// Both may be ready at once; an answer that made it is used.
		select {
		case answer = <-done:
		default:
			answer.err = limited.Err()
		}
	}
	err := answer.err
	if err == nil {
		return answer.value, true
	}
	var none T
	// The caller giving up is not the store's failure, and the call ends with ctx's error.
	if ctx.Err() != nil {
		return none, false
	}
	if errors.Is(err, context.DeadlineExceeded) {
		err = fmt.Errorf("detoxify: the cache store's %s took longer than %s: %w",
			operation, c.cacheTimeout, err)
	}
	if c.onCacheError != nil {
		func() {
			// A handler that panics must not fail the call either.
			defer func() { _ = recover() }()
			c.onCacheError(operation, err)
		}()
	}
	return none, false
}
