package detoxify

import (
	"sync"
	"testing"
	"time"
)

type fakeClock struct{ at time.Time }

func (c *fakeClock) now() time.Time { return c.at }

func TestLRUEvictsTheLeastRecentlyUsed(t *testing.T) {
	clock := &fakeClock{at: time.Unix(0, 0)}
	cache := newLRU[string, int](2, time.Hour, clock.now)

	cache.set("a", 1)
	cache.set("b", 2)
	cache.get("a") // b is now the least recently used
	cache.set("c", 3)

	if _, ok := cache.get("b"); ok {
		t.Error("b was kept")
	}
	if value, ok := cache.get("a"); !ok || value != 1 {
		t.Errorf("a = %v, %v", value, ok)
	}
	if value, ok := cache.get("c"); !ok || value != 3 {
		t.Errorf("c = %v, %v", value, ok)
	}
	if cache.len() != 2 {
		t.Errorf("len %d, want 2", cache.len())
	}
}

func TestLRUSettingAKeyAgainReplacesIt(t *testing.T) {
	cache := newLRU[string, int](2, time.Hour, time.Now)

	cache.set("a", 1)
	cache.set("a", 2)

	if value, _ := cache.get("a"); value != 2 || cache.len() != 1 {
		t.Errorf("a = %d with %d entries", value, cache.len())
	}
}

func TestLRUAgeIsMeasuredFromStoringNotReading(t *testing.T) {
	clock := &fakeClock{at: time.Unix(0, 0)}
	cache := newLRU[string, int](10, time.Hour, clock.now)

	cache.set("a", 1)
	clock.at = clock.at.Add(59 * time.Minute)
	if _, ok := cache.get("a"); !ok {
		t.Fatal("a expired early")
	}
	clock.at = clock.at.Add(time.Minute)
	if _, ok := cache.get("a"); ok {
		t.Error("a outlived its age because it was read")
	}
	if cache.len() != 0 {
		t.Error("the expired entry was kept")
	}
}

func TestLRUWithNoMaxAgeKeepsUntilEvicted(t *testing.T) {
	clock := &fakeClock{at: time.Unix(0, 0)}
	cache := newLRU[string, int](10, -1, clock.now)

	cache.set("a", 1)
	clock.at = clock.at.Add(1000 * time.Hour)
	if _, ok := cache.get("a"); !ok {
		t.Error("a expired")
	}
}

func TestLRUOfSizeZeroKeepsNothing(t *testing.T) {
	cache := newLRU[string, int](0, time.Hour, time.Now)

	cache.set("a", 1)
	if _, ok := cache.get("a"); ok {
		t.Error("a was kept")
	}
}

func TestLRUIsSafeForConcurrentUse(t *testing.T) {
	cache := newLRU[int, int](50, time.Hour, time.Now)
	var wait sync.WaitGroup

	for worker := range 8 {
		wait.Add(1)
		go func() {
			defer wait.Done()
			for i := range 1000 {
				cache.set((worker*i)%100, i)
				cache.get(i % 100)
			}
		}()
	}
	wait.Wait()
	if cache.len() > 50 {
		t.Errorf("len %d, over the maximum", cache.len())
	}
}
