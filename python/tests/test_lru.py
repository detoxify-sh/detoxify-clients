from __future__ import annotations

import threading

import pytest

from detoxify_sh import CacheOptions
from detoxify_sh._lru import LRUCache


class Clock:
    def __init__(self) -> None:
        self.now = 0.0

    def __call__(self) -> float:
        return self.now


def test_returns_what_was_stored_and_nothing_for_a_key_it_does_not_hold() -> None:
    cache: LRUCache[str, int] = LRUCache()
    cache.set("a", 1)
    assert cache.get("a") == 1
    assert cache.get("b") is None


def test_defaults_to_1000_entries_kept_six_hours() -> None:
    cache: LRUCache[str, int] = LRUCache()
    assert cache.max_size == 1000
    assert cache.max_age == 6 * 60 * 60


def test_evicts_the_least_recently_used_where_reading_an_entry_uses_it() -> None:
    cache: LRUCache[str, int] = LRUCache(CacheOptions(max_size=2))
    cache.set("a", 1)
    cache.set("b", 2)
    cache.get("a")
    cache.set("c", 3)
    assert cache.get("b") is None
    assert cache.get("a") == 1
    assert cache.get("c") == 3
    assert len(cache) == 2


def test_expires_an_entry_max_age_after_it_was_stored_however_often_it_is_read() -> None:
    clock = Clock()
    cache: LRUCache[str, int] = LRUCache(CacheOptions(max_age=100, clock=clock))
    cache.set("a", 1)
    clock.now = 60
    assert cache.get("a") == 1
    clock.now = 99
    assert cache.get("a") == 1
    clock.now = 100
    assert cache.get("a") is None
    assert len(cache) == 0


def test_keeps_entries_indefinitely_with_max_age_none() -> None:
    clock = Clock()
    cache: LRUCache[str, int] = LRUCache(CacheOptions(max_age=None, clock=clock))
    cache.set("a", 1)
    clock.now = 365 * 24 * 60 * 60
    assert cache.get("a") == 1


def test_replaces_an_entry_stored_again_and_restarts_its_age() -> None:
    clock = Clock()
    cache: LRUCache[str, int] = LRUCache(CacheOptions(max_size=2, max_age=100, clock=clock))
    cache.set("a", 1)
    cache.set("b", 2)
    clock.now = 90
    cache.set("a", 10)
    assert len(cache) == 2
    clock.now = 180
    assert cache.get("a") == 10
    assert cache.get("b") is None


def test_keeps_nothing_with_max_size_0() -> None:
    cache: LRUCache[str, int] = LRUCache(CacheOptions(max_size=0))
    cache.set("a", 1)
    assert cache.get("a") is None


def test_clears() -> None:
    cache: LRUCache[str, int] = LRUCache()
    cache.set("a", 1)
    cache.clear()
    assert cache.get("a") is None


@pytest.mark.parametrize(
    "options",
    [
        CacheOptions(max_size=-1),
        CacheOptions(max_size=1.5),  # type: ignore[arg-type]
        CacheOptions(max_size=True),
        CacheOptions(max_age=0),
        CacheOptions(max_age=-5),
        CacheOptions(max_age=float("nan")),
    ],
)
def test_refuses_a_size_or_an_age_that_makes_no_sense(options: CacheOptions) -> None:
    with pytest.raises(ValueError):
        LRUCache(options)


def test_is_safe_to_share_between_threads() -> None:
    cache: LRUCache[int, int] = LRUCache(CacheOptions(max_size=50))

    def work(offset: int) -> None:
        for i in range(2000):
            cache.set((offset + i) % 200, i)
            cache.get((offset * 7 + i) % 200)

    threads = [threading.Thread(target=work, args=(n,)) for n in range(8)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    assert len(cache) == 50
