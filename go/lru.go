package detoxify

import (
	"container/list"
	"sync"
	"time"
)

// Defaults for CacheOptions.
const (
	DefaultCacheMaxSize = 1000
	DefaultCacheMaxAge  = 6 * time.Hour
)

// CacheOptions says how a Client keeps the results of recent calls. Pass it to WithCache;
// WithCache(nil) turns the cache off.
type CacheOptions struct {
	// MaxSize is how many results to keep; the least recently used goes first. 0 keeps none,
	// which turns the cache off, so set it whenever you set MaxAge.
	MaxSize int
	// MaxAge is how long a result is kept after it was fetched, however often it is read.
	// 0 means the default, six hours; a negative value keeps a result until it is evicted.
	MaxAge time.Duration
}

// lru is a least-recently-used cache with an optional time to live. The list runs from most
// to least recently used.
//
// Reading an entry makes it recently used but does not extend its life: the age is measured
// from when it was stored, so a result read constantly is still refetched after maxAge (and a
// change of model on the server is picked up).
type lru[K comparable, V any] struct {
	maxSize int
	maxAge  time.Duration // <= 0: never expires
	now     func() time.Time

	mu      sync.Mutex // a Client is shared between goroutines
	order   *list.List
	entries map[K]*list.Element
}

type lruEntry[K comparable, V any] struct {
	key      K
	value    V
	storedAt time.Time
}

func newLRU[K comparable, V any](maxSize int, maxAge time.Duration, now func() time.Time) *lru[K, V] {
	return &lru[K, V]{
		maxSize: maxSize,
		maxAge:  maxAge,
		now:     now,
		order:   list.New(),
		entries: make(map[K]*list.Element),
	}
}

func (c *lru[K, V]) get(key K) (V, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	var zero V

	element, ok := c.entries[key]
	if !ok {
		return zero, false
	}
	entry := element.Value.(*lruEntry[K, V])
	// time.Time from time.Now carries a monotonic reading, so Sub is not fooled by the wall
	// clock being set back or forward.
	if c.maxAge > 0 && c.now().Sub(entry.storedAt) >= c.maxAge {
		c.order.Remove(element)
		delete(c.entries, key)
		return zero, false
	}
	c.order.MoveToFront(element)
	return entry.value, true
}

func (c *lru[K, V]) set(key K, value V) {
	if c.maxSize <= 0 {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()

	if element, ok := c.entries[key]; ok {
		c.order.Remove(element)
		delete(c.entries, key)
	}
	if c.order.Len() >= c.maxSize {
		oldest := c.order.Back()
		c.order.Remove(oldest)
		delete(c.entries, oldest.Value.(*lruEntry[K, V]).key)
	}
	c.entries[key] = c.order.PushFront(&lruEntry[K, V]{key: key, value: value, storedAt: c.now()})
}

func (c *lru[K, V]) len() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.order.Len()
}
