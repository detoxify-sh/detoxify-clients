from __future__ import annotations

import hashlib
from typing import Callable, Literal, Protocol

#: What every key starts with. The version is here, so a later format never reads as this one.
CACHE_KEY_PREFIX = "detoxify:v4:"
# The model a request that names none is scored by.
DEFAULT_MODEL = "detoxify"
#: How long, in seconds, a store is asked to keep a result: six hours.
DEFAULT_CACHE_TTL_SECONDS = 6 * 60 * 60
#: How long, in seconds, one read or write of a store may take.
DEFAULT_CACHE_TIMEOUT = 0.25

#: Which operation of a store failed.
CacheOperation = Literal["get", "set"]
#: Told when a cache store fails or is too slow.
CacheErrorHook = Callable[[Exception, CacheOperation], None]


class CacheStore(Protocol):
    """Somewhere to keep results other than this process's memory.

    Redis, a database table, anything that can keep a string under a key for a while. Give
    one as ``cache`` and every process that shares it shares the results.
    ``detoxify_sh.cache`` makes one from a connection you already have.

    A store never fails a call: a ``get`` that raises is a miss, and a ``set`` that raises
    is dropped (see ``cache_timeout`` and ``on_cache_error``).
    """

    def get(self, key: str) -> str | None:
        """The string kept under ``key``, or None when there is none."""
        ...

    def set(self, key: str, value: str, ttl_seconds: int) -> object:
        """Keeps ``value`` under ``key`` for ``ttl_seconds``."""
        ...


class AsyncCacheStore(Protocol):
    """A ``CacheStore`` whose ``get`` and ``set`` are coroutines, for ``AsyncDetoxify``."""

    async def get(self, key: str) -> str | None: ...

    async def set(self, key: str, value: str, ttl_seconds: int) -> object: ...


def is_cache_store(value: object) -> bool:
    return callable(getattr(value, "get", None)) and callable(getattr(value, "set", None))


def cache_key(base_url: str, text: str, model: str | None = None) -> str:
    """The key a result is kept under.

    A hash of the address, the model and the text, never the text itself, so a store holds
    nothing a person wrote. The same in every Detoxify client, so clients in different
    languages share one store. ``model`` is the model the request names, if it names one.
    """
    base = base_url.rstrip("/")
    # No model named and the default named are one request to the API, so they are one key.
    hashed = f"{base}\n{DEFAULT_MODEL if model is None else model}\n{text}"

    return CACHE_KEY_PREFIX + hashlib.sha256(hashed.encode("utf-8")).hexdigest()


def checked_ttl(ttl_seconds: int | None) -> int | None:
    """An adapter's own lifetime, or the reason it cannot be one."""
    if ttl_seconds is not None and (
        isinstance(ttl_seconds, bool) or not isinstance(ttl_seconds, int) or ttl_seconds < 1
    ):
        raise ValueError("ttl_seconds must be a whole number of seconds, 1 or more.")

    return ttl_seconds
