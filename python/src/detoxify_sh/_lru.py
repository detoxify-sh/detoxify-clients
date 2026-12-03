from __future__ import annotations

import threading
import time
from collections import OrderedDict
from dataclasses import dataclass, field
from typing import Callable, Generic, Hashable, TypeVar

#: How many results a client keeps by default.
DEFAULT_CACHE_MAX_SIZE = 1000
#: How long, in seconds, a client keeps a result by default: six hours.
DEFAULT_CACHE_MAX_AGE = 6 * 60 * 60.0


@dataclass(frozen=True)
class CacheOptions:
    """How a client keeps the results of recent calls.

    ``max_size`` results are kept, the least recently used going first; 0 keeps none.
    ``max_age`` is how long, in seconds, a result is kept after it was fetched, however often it
    is read; None keeps it until it is pushed out. ``clock`` is for tests: a monotonic clock in
    seconds.
    """

    max_size: int = DEFAULT_CACHE_MAX_SIZE
    max_age: float | None = DEFAULT_CACHE_MAX_AGE
    clock: Callable[[], float] = field(default=time.monotonic, repr=False, compare=False)


K = TypeVar("K", bound=Hashable)
V = TypeVar("V")


class LRUCache(Generic[K, V]):
    """A least-recently-used cache with an optional time to live.

    Reading an entry makes it recently used but does not extend its life: its age is measured
    from when it was stored, so a result read constantly is still refetched after ``max_age``
    (and a change of model on the server is picked up). Safe to share between threads.
    """

    def __init__(self, options: CacheOptions | None = None) -> None:
        options = options or CacheOptions()
        if isinstance(options.max_size, bool) or not isinstance(options.max_size, int) or options.max_size < 0:
            raise ValueError("cache max_size must be a whole number, 0 or more.")
        if options.max_age is not None and not options.max_age > 0:
            raise ValueError("cache max_age must be more than 0, or None.")
        self.max_size = options.max_size
        self.max_age = options.max_age
        self._clock = options.clock
        self._entries: OrderedDict[K, tuple[V, float]] = OrderedDict()
        self._lock = threading.Lock()

    def __len__(self) -> int:
        return len(self._entries)

    def get(self, key: K) -> V | None:
        with self._lock:
            entry = self._entries.get(key)
            if entry is None:
                return None
            value, stored_at = entry
            if self.max_age is not None and self._clock() - stored_at >= self.max_age:
                del self._entries[key]
                return None
            self._entries.move_to_end(key)

            return value

    def set(self, key: K, value: V) -> None:
        if self.max_size == 0:
            return
        with self._lock:
            self._entries.pop(key, None)
            if len(self._entries) >= self.max_size:
                self._entries.popitem(last=False)
            self._entries[key] = (value, self._clock())

    def clear(self) -> None:
        with self._lock:
            self._entries.clear()
