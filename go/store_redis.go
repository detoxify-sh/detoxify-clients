package detoxify

import (
	"context"
	"errors"
	"time"
)

// ErrCacheMiss is what a RedisOptions.Get may return when there is nothing under the key,
// if its client has no error of its own for that (see RedisOptions.NotFound).
var ErrCacheMiss = errors.New("detoxify: nothing is kept under the key")

// RedisOptions are the two commands a RedisStore sends, written with your own Redis client.
// With go-redis:
//
//	detoxify.RedisOptions{
//		Get: func(ctx context.Context, key string) (string, error) {
//			return rdb.Get(ctx, key).Result()
//		},
//		Set: func(ctx context.Context, key, value string, ttl time.Duration) error {
//			return rdb.Set(ctx, key, value, ttl).Err()
//		},
//		NotFound: redis.Nil,
//	}
type RedisOptions struct {
	// Get sends GET key and returns the string.
	Get func(ctx context.Context, key string) (string, error)
	// Set sends SET key value with ttl as its expiry.
	Set func(ctx context.Context, key, value string, ttl time.Duration) error
	// NotFound is the error your client's Get gives when there is nothing under the key:
	// redis.Nil in go-redis. Without it every miss is reported as a failure. An error is
	// matched with errors.Is; Get may return ErrCacheMiss instead.
	NotFound error
	// TTL is how long a result is kept, in place of the client's six hours. 0 leaves it;
	// otherwise a second or more.
	TTL time.Duration
}

// A RedisStore keeps results in Redis, or anything that speaks its protocol (Valkey, KeyDB,
// Dragonfly). Make one with NewRedisStore.
type RedisStore struct {
	options RedisOptions
}

// NewRedisStore returns a store that keeps results in Redis through a client you have
// already connected. This package depends on no Redis client; it calls yours. It panics
// without a Get and a Set, or with a TTL under a second, as New does on a setting that
// cannot work.
func NewRedisStore(options RedisOptions) *RedisStore {
	if options.Get == nil || options.Set == nil {
		panic("detoxify: NewRedisStore needs a Get and a Set")
	}
	checkTTL(options.TTL)
	return &RedisStore{options}
}

// Get implements CacheStore.
func (s *RedisStore) Get(ctx context.Context, key string) (string, bool, error) {
	value, err := s.options.Get(ctx, key)
	switch {
	case err == nil:
		return value, true, nil
	case errors.Is(err, ErrCacheMiss),
		s.options.NotFound != nil && errors.Is(err, s.options.NotFound):
		return "", false, nil
	default:
		return "", false, err
	}
}

// Set implements CacheStore.
func (s *RedisStore) Set(ctx context.Context, key, value string, ttl time.Duration) error {
	if s.options.TTL != 0 {
		ttl = s.options.TTL
	}
	return s.options.Set(ctx, key, value, ttl)
}

// checkTTL panics on an adapter's lifetime that cannot work. Stores count in whole seconds.
func checkTTL(ttl time.Duration) {
	if ttl != 0 && ttl < time.Second {
		panic("detoxify: TTL must be a second or more")
	}
}
