from __future__ import annotations

import asyncio
import inspect
import json
import math
import os
import platform
import random
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
from typing import Any, Awaitable, Callable, Iterable, Literal, TypeVar, cast
from urllib.parse import quote

import httpx

from ._errors import DetoxifyError, ErrorDetail, NetworkError, configuration_error, error_class_for
from ._lru import CacheOptions, LRUCache
from ._segments import max_text_length_of, segments_of
from ._store import (
    DEFAULT_CACHE_TIMEOUT,
    DEFAULT_CACHE_TTL_SECONDS,
    AsyncCacheStore,
    CacheErrorHook,
    CacheOperation,
    CacheStore,
    DEFAULT_MODEL,
    cache_key,
    is_cache_store,
)
from ._version import __version__

DEFAULT_BASE_URL = "https://api.detoxify.sh"
#: How long ``wait_for_result`` waits for a result unless told otherwise, in seconds.
DEFAULT_WAIT_TIMEOUT = 60.0

# The waits between ``wait_for_result``'s asks: half a second, doubling, never over five.
_FIRST_WAIT_SECONDS = 0.5
_LONGEST_WAIT_SECONDS = 5.0

SCORE_FIELDS = (
    "toxicity",
    "severe_toxicity",
    "obscene",
    "threat",
    "insult",
    "identity_attack",
    "sexual_explicit",
)

#: Where the client runs. ``"server"``: on your server, with your API key. ``"client"``: in an
#: app on someone else's machine, where an API key must never be, with a publishable key your
#: server minted. A client given a publishable key is in client mode without being told.
Mode = Literal["server", "client"]

_API_KEY_PREFIX = "dtx_"
_PUBLISHABLE_KEY_PREFIX = "dtxp_"

# Codes that may succeed if the same call is made again.
_RETRIED_CODES = frozenset(
    {
        "rate_limited",
        "overloaded",
        "auth_unavailable",
        "metering_unavailable",
        "analysis_failed",
        "analysis_timeout",
    }
)

# The longest wait a Retry-After can ask for; a longer one is waited this long.
_MAX_RETRY_AFTER_SECONDS = 60


@dataclass(frozen=True)
class Scores:
    """Probabilities from 0 to 1 that the text is each of these.

    ``toxicity`` is always there. The others are the ones the model's answer had: the default
    model (``original``) answers with the first six, ``unbiased`` with all seven, and another
    may answer with ``toxicity`` alone. A score the answer did not have is None.
    """

    toxicity: float
    severe_toxicity: float | None = None
    obscene: float | None = None
    threat: float | None = None
    insult: float | None = None
    identity_attack: float | None = None
    sexual_explicit: float | None = None


@dataclass(frozen=True)
class AnalyzeResult:
    #: The model that produced the scores.
    model: str
    scores: Scores


@dataclass(frozen=True)
class PublishableKey:
    """A publishable key, as ``create_publishable_key`` returns it."""

    #: The key's id, which its usage is listed under. Not a credential.
    id: str
    #: The key itself (``dtxp_…``): what you send to the browser or device.
    key: str
    #: When it stops working, ISO 8601, as the API wrote it.
    expires_at: str
    allowed_origins: tuple[str, ...] | None
    device_key: str | None
    max_units: int | None
    label: str | None


@dataclass(frozen=True)
class Submission:
    """What ``submit`` answers with: where the result will be."""

    #: The result's id: what ``get_result`` takes, and what a webhook's delivery names.
    id: str
    #: Always ``"pending"``: the text has been taken, not scored.
    status: str
    environment: str


@dataclass(frozen=True)
class ResultError:
    """Why an asynchronous call could not be scored: one of the API's error codes, and its
    meaning."""

    code: str
    message: str


@dataclass(frozen=True)
class AsyncResult:
    """The result of an asynchronous call, as ``get_result`` finds it: not scored yet, scored,
    or failed. Tell them apart by ``status``."""

    id: str
    #: ``"pending"``, ``"completed"`` or ``"failed"``.
    status: Literal["pending", "completed", "failed"]
    #: When completed, what ``analyze`` would have answered; None otherwise.
    result: AnalyzeResult | None = None
    #: When failed, why; None otherwise.
    error: ResultError | None = None


class _FromEnvironment:
    def __repr__(self) -> str:
        return "<DETOXIFY_API_KEY>"


#: The default for ``api_key``: read ``DETOXIFY_API_KEY``.
FROM_ENVIRONMENT: Any = _FromEnvironment()

_T = TypeVar("_T")


@dataclass(frozen=True)
class _Request:
    """One request to the API: what is sent, and the status that is its answer."""

    method: Literal["GET", "POST"]
    path: str
    body: bytes | None
    ok: int


@dataclass(frozen=True)
class _Failure:
    """An attempt that did not succeed: its error, and whether trying again may help."""

    error: DetoxifyError
    retried: bool


class _Base:
    def __init__(
        self,
        api_key: str | None,
        mode: str | None,
        publishable_key: object,
        model: str | None,
        base_url: str,
        timeout: float,
        max_retries: int,
        cache: CacheOptions | CacheStore | AsyncCacheStore | bool | None,
        split_long_texts: bool,
        cache_timeout: float,
        on_cache_error: CacheErrorHook | None,
    ) -> None:
        if mode is None:
            # A publishable key, or a way to fetch one, says where the client runs.
            mode = "server" if publishable_key is None else "client"
        if mode not in ("server", "client"):
            raise configuration_error('mode must be "server" or "client".')
        #: ``"server"`` or ``"client"``.
        self.mode: Mode = "client" if mode == "client" else "server"
        self._api_key: str | None = None
        # Client mode: the key in use, and how to get another.
        self._publishable_key: str | None = None
        self._provider: Callable[[], Any] | None = None

        if self.mode == "client":
            # The environment is not read at all: an app may run where a server's variable is set.
            if api_key is not FROM_ENVIRONMENT and api_key:
                raise configuration_error(
                    "An API key must not be used in client mode: anyone using the app could read it. "
                    "Mint a publishable key on your server (create_publishable_key) and pass it as "
                    "publishable_key."
                )
            if callable(publishable_key):
                self._provider = publishable_key
            elif publishable_key is not None:
                self._publishable_key = _checked_publishable_key(publishable_key)
        else:
            if api_key is FROM_ENVIRONMENT:
                api_key = os.environ.get("DETOXIFY_API_KEY") or None
            self._api_key = api_key or None
            if self._api_key is not None and self._api_key.startswith(_PUBLISHABLE_KEY_PREFIX):
                raise configuration_error(
                    "A publishable key is for client mode: pass it as publishable_key."
                )
            if publishable_key is not None:
                raise configuration_error('publishable_key is for client mode, not mode="server".')
        #: The model calls are scored with unless they name one; None for the API's default.
        self.model: str | None = _checked_model(model)
        self.base_url = base_url.rstrip("/")
        self.timeout = timeout
        self.max_retries = max_retries
        self.split_long_texts = split_long_texts
        # Results are kept in a store when given one, and otherwise in memory.
        self._store: Any = None
        self._cache: LRUCache[str, AnalyzeResult] | None = None
        if is_cache_store(cache):
            self._store = cache
        elif cache is not None and cache is not False:
            self._cache = LRUCache(None if cache is True else cast(CacheOptions, cache))
        if isinstance(cache_timeout, bool) or not cache_timeout > 0:
            raise ValueError("cache_timeout must be more than 0.")
        self.cache_timeout = cache_timeout
        self._on_cache_error = on_cache_error

    def __repr__(self) -> str:
        return f"{type(self).__name__}(base_url={self.base_url!r})"

    def _segments(self, text: str, model: str | None) -> tuple[list[str], str | None]:
        """The texts to send for this one, in order, one request's worth each; and the model
        in force for them: the call's, else the client's, else none."""
        if not isinstance(text, str):
            raise TypeError("analyze() takes the text to analyze, as a str.")
        model = _checked_model(model) or self.model
        segments = segments_of(text, max_text_length_of(model)) if self.split_long_texts else [text]

        return segments, model

    def _server_only(self, what: str) -> None:
        """Asynchronous calls and their results are a server's: the API refuses a publishable
        key for them, so a client in client mode says so before sending anything."""
        if self.mode != "server":
            raise configuration_error(
                f"A client in client mode cannot {what}: do it on your server, with your API key."
            )

    def _submitting(self, text: str, environment: str, model: str | None) -> str | None:
        """What ``submit`` and ``submit_large`` check before sending anything. Returns the
        model in force: the call's, else the client's, else none."""
        self._server_only("make an asynchronous call")
        if not isinstance(text, str):
            raise TypeError("submit() takes the text to analyze, as a str.")
        if not isinstance(environment, str) or not environment:
            raise TypeError(
                "submit() takes the environment whose webhooks get the result: "
                'environment="production".'
            )

        return _checked_model(model) or self.model

    def _result_request(self, id: str) -> _Request:
        """The request for a result, or the reason this client cannot make one."""
        self._server_only("fetch a result")
        if not isinstance(id, str) or not id:
            raise TypeError("get_result() takes the result's id, as a str.")

        return _Request("GET", f"/v1/results/{_path_segment(id)}", None, 200)

    def _headers(self, credential: str | None, request: _Request) -> dict[str, str]:
        headers = {
            "accept": "application/json",
            "user-agent": f"detoxify-sh-python/{__version__} (python/{platform.python_version()})",
        }
        if request.body is not None:
            headers["content-type"] = "application/json"
        if credential:
            headers["authorization"] = f"Bearer {credential}"

        return headers

    def _mint_request(
        self,
        expires_in: int | None,
        allowed_origins: Iterable[str] | None,
        device_key: str | None,
        max_units: int | None,
        label: str | None,
    ) -> bytes:
        """The body of a request to mint, or the reason this client cannot make one."""
        if self.mode != "server":
            raise configuration_error(
                "A client in client mode cannot mint publishable keys: do it on your server."
            )
        if not self._api_key:
            raise configuration_error("Minting a publishable key needs your API key.")
        if isinstance(allowed_origins, str):
            # A str is iterable, and would be sent as a list of its characters.
            raise TypeError("allowed_origins takes a list of origins, not one str.")
        body: dict[str, Any] = {}
        if expires_in is not None:
            body["expires_in"] = expires_in
        if allowed_origins is not None:
            body["allowed_origins"] = list(allowed_origins)
        if device_key is not None:
            body["device_key"] = device_key
        if max_units is not None:
            body["max_units"] = max_units
        if label is not None:
            body["label"] = label

        return _encode(body)

    def _refreshes(self, error: DetoxifyError, credential: str | None, refreshed: bool) -> bool:
        """Whether this failure is an expired key to replace, not an error to raise or wait out.

        Once for each call, so a server handing out dead keys ends in its error, not in a loop.
        """
        return (
            error.code == "publishable_key_expired"
            and self._provider is not None
            and bool(credential)
            and not refreshed
        )

    def _cache_failed(self, error: Exception, operation: CacheOperation) -> None:
        """A store's read or write failed. That never fails the call: it is only reported."""
        if self._on_cache_error is None:
            return
        try:
            self._on_cache_error(error, operation)
        except Exception:
            # A hook that raises must not fail the call either.
            pass

    def _cache_was_slow(self, started: float, operation: CacheOperation) -> None:
        """Reports a blocking store call that outlasted the limit; it could not be abandoned."""
        if time.monotonic() - started > self.cache_timeout:
            self._cache_failed(_too_slow(operation), operation)

    def _delay(self, error: DetoxifyError, retry: int) -> float:
        if error.retry_after is not None:
            return float(min(error.retry_after, _MAX_RETRY_AFTER_SECONDS))

        return 0.5 * 2.0**retry * (0.5 + random.random())

    def _network_error(self, cause: httpx.TransportError) -> NetworkError:
        timed_out = isinstance(cause, httpx.TimeoutException)

        return NetworkError(
            f"The API did not answer within {self.timeout:g} s."
            if timed_out
            else "The API could not be reached.",
            code=None,
            status=None,
        )


class Detoxify(_Base):
    """The Detoxify API.

    >>> detoxify = Detoxify()  # reads DETOXIFY_API_KEY
    >>> result = detoxify.analyze("You are a wonderful person")
    >>> result.scores.toxicity

    Calls that may succeed when repeated (rate limits, a busy or briefly unavailable service,
    network failures) are retried, waiting as the API asks or backing off. A call the API
    served but whose answer was lost on the way back is charged again when retried.

    ``api_key`` defaults to ``DETOXIFY_API_KEY``; None calls without a key, with the small
    anonymous allowance. ``timeout`` is per attempt, in seconds. Use it as a context manager,
    or call ``close()``, to release its connections.

    Results are kept in memory, so analyzing the same text again neither calls the API nor is
    charged: by default 1000 of them, each for six hours. ``cache`` takes ``CacheOptions`` to
    change that, or False (or None) to keep none. Errors are never kept.

    ``cache`` also takes a store (``CacheStore``; ``detoxify_sh.cache`` has ones for Redis and
    SQL databases), and results are then kept there and not in memory, shared by every
    process that uses it. A store never fails a call: a read that raises is a miss, a write
    that raises is dropped, and ``on_cache_error(error, operation)`` hears of it.
    ``cache_timeout`` is the seconds one read or write may take (default 0.25). This client
    cannot abandon a call it is waiting for, so give the same limit to your driver (its
    socket or statement timeout); a store call that outlasts it is reported, no more.

    ``model`` names the model to score with, for every call that does not name one itself:
    ``"textdetox"``, say, which reads many languages, returns only ``toxicity``, needs a paid
    plan and costs more units. Default: none, which is the API's default model (``original``).

    A text longer than the model takes in one request (``MAX_TEXT_LENGTHS``) is sent as several,
    cut between sentences where it can be. Each segment is a request of its own, and is
    charged as one. With ``split_long_texts=False`` a long text is sent whole and the API
    refuses it (``InvalidRequestError``).

    In an app on someone else's machine, never use your API key. Your server mints a
    short-lived publishable key (``create_publishable_key``), and the app uses that:
    ``Detoxify(publishable_key=fetch_key)``, where ``fetch_key`` is a function that gets one
    from your server. It is called before the first request and again when the API says the
    key has expired. A client given a publishable key is in client mode without being told
    (``mode`` exists to say otherwise): ``DETOXIFY_API_KEY`` is never read and an API key is
    refused.
    """

    def __init__(
        self,
        api_key: str | None = FROM_ENVIRONMENT,
        *,
        mode: Mode | None = None,
        publishable_key: str | Callable[[], str] | None = None,
        model: str | None = None,
        base_url: str = DEFAULT_BASE_URL,
        timeout: float = 30.0,
        max_retries: int = 2,
        cache: CacheOptions | CacheStore | bool | None = True,
        cache_timeout: float = DEFAULT_CACHE_TIMEOUT,
        on_cache_error: CacheErrorHook | None = None,
        split_long_texts: bool = True,
        http_client: httpx.Client | None = None,
        sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        super().__init__(
            api_key, mode, publishable_key, model, base_url, timeout, max_retries, cache,
            split_long_texts, cache_timeout, on_cache_error,
        )
        if self._store is not None and inspect.iscoroutinefunction(self._store.get):
            raise TypeError("That cache store is for AsyncDetoxify: its get is a coroutine.")
        self._http = http_client or httpx.Client()
        self._owns_http = http_client is None
        self._sleep = sleep
        # Held while a key is fetched, so threads that need one together share one fetch.
        self._key_lock = threading.Lock()

    def create_publishable_key(
        self,
        *,
        expires_in: int | None = None,
        allowed_origins: Iterable[str] | None = None,
        device_key: str | None = None,
        max_units: int | None = None,
        label: str | None = None,
    ) -> PublishableKey:
        """Server mode. Mints a publishable key for a browser or device to call the API with.

        Your API key then never leaves your server: send the result's ``key`` to the client.
        Its calls count against your account exactly as your own do. Minting is free.

        ``expires_in`` is seconds until the key expires, 60 to 86400 (default 3600).
        ``allowed_origins`` are the origins it may be used from, such as
        ``https://app.example.com`` or ``https://*.example.com``; browsers enforce this, and a
        program can send any origin, so also keep the key short-lived or capped.
        ``device_key`` locks it to one device: the thumbprint of the device key the app made.
        ``max_units`` is the most units it may use in its life. ``label`` is your own name for
        whoever the key is for, shown beside its usage; no personal data.
        """
        body = self._mint_request(expires_in, allowed_origins, device_key, max_units, label)

        return self._call(_Request("POST", "/v1/publishable-keys", body, 200), _read_publishable_key)

    def submit(self, text: str, *, environment: str, model: str | None = None) -> Submission:
        """Server mode. Hands a text over to be scored later, and returns at once with the id
        its result will have.

        When it is scored, the webhooks of ``environment`` (one of your account's
        environments: ``"production"``, say) are each sent the result; check a delivery with
        ``verify_webhook``. ``get_result`` and ``wait_for_result`` fetch it by the id. Needs a
        paid plan. Costs what ``analyze`` costs, once it is scored. ``model`` names the model
        to score this text with, in place of the client's.

        The text is sent whole: one longer than the model takes is refused by the API
        (``InvalidRequestError``). Use ``submit_large`` for those. Nothing is read from or
        kept in the cache.
        """
        model = self._submitting(text, environment, model)

        return self._call(_submit_request(text, environment, model), _read_submission)

    def submit_large(
        self, text: str, *, environment: str, model: str | None = None
    ) -> list[Submission]:
        """``submit`` for a text of any length: a text longer than the model takes is sent in
        segments, cut as ``analyze`` cuts it (whatever ``split_long_texts`` says), and each
        segment is a submission of its own, with its own id and its own delivery. One
        submission per segment, in order; always a list.

        Segments are sent one after another. The first error is raised and nothing more is
        sent, but the segments already taken stay taken: they are scored, charged and
        delivered.
        """
        model = self._submitting(text, environment, model)

        return [
            self._call(_submit_request(segment, environment, model), _read_submission)
            for segment in segments_of(text, max_text_length_of(model))
        ]

    def get_result(self, id: str) -> AsyncResult:
        """Server mode. The result of an asynchronous call, by the id ``submit`` answered with:
        ``pending``, ``completed`` with the scores, or ``failed`` with why.

        A failed result is returned, not raised. An id that is not yours, or is no longer kept
        (three days after your last call for it), raises a ``DetoxifyError`` of code
        ``not_found``. Free.
        """
        return self._call(self._result_request(id), _read_async_result)

    def wait_for_result(self, id: str, *, timeout: float = DEFAULT_WAIT_TIMEOUT) -> AsyncResult:
        """Server mode. Asks for a result until it is no longer pending, and returns it:
        ``completed`` or ``failed``.

        It asks at once, then after half a second, then after twice as long each time up to
        five seconds. If the waits would add up to more than ``timeout`` seconds (default 60),
        it raises a ``DetoxifyError`` of code ``wait_timeout``: the result may still come, so
        ask again later or rely on your webhook.
        """
        wait, waited = _FIRST_WAIT_SECONDS, 0.0

        while True:
            result = self.get_result(id)
            if result.status != "pending":
                return result
            if waited + wait > timeout:
                raise _wait_timeout(waited)
            self._sleep(wait)
            waited += wait
            wait = min(wait * 2, _LONGEST_WAIT_SECONDS)

    def analyze(self, text: str, *, model: str | None = None) -> AnalyzeResult:
        """Scores one piece of text. Raises ``DetoxifyError`` (or one of its subclasses).

        ``model`` names the model to score this text with, in place of the client's.

        A text too long for one request is sent in segments (see ``split_long_texts``), and
        each score is the highest among them: a text is as toxic as its worst part. Use
        ``analyze_segments`` for each segment's own scores.
        """
        return _worst_of(self.analyze_segments(text, model=model))

    def analyze_segments(self, text: str, *, model: str | None = None) -> list[AnalyzeResult]:
        """Scores a text segment by segment.

        Returns one result for each segment the text was sent in, in order: always a list,
        of one result when the text fits in one request (or ``split_long_texts`` is off).
        Segments are sent one after another; the first error is raised and nothing more is
        sent. ``model`` names the model to score this text with, in place of the client's.
        """
        segments, model = self._segments(text, model)

        return [self._analyze_one(segment, model) for segment in segments]

    def _analyze_one(self, text: str, model: str | None) -> AnalyzeResult:
        """One request's worth of text: from the cache, or from the API with retries."""
        store = self._store
        if store is not None:
            key = cache_key(self.base_url, text, model)
            cached = _decode_result(self._store_call("get", lambda: store.get(key)))
        else:
            key = _memory_key(text, model)
            cached = self._cache.get(key) if self._cache is not None else None
        if cached is not None:
            return cached
        result = self._call(_Request("POST", "/v1/analyze", _analyze_body(text, model), 200), _read_result)
        if store is not None:
            self._store_call("set", lambda: store.set(key, _encode_result(result), DEFAULT_CACHE_TTL_SECONDS))
        elif self._cache is not None:
            self._cache.set(key, result)

        return result

    def _store_call(self, operation: CacheOperation, call: Callable[[], Any]) -> Any:
        """One read or write of the store. It may raise, and that must not fail the call."""
        started = time.monotonic()
        try:
            answer = call()
        except Exception as error:
            self._cache_failed(error, operation)
            return None
        self._cache_was_slow(started, operation)

        return answer

    def _call(self, request: _Request, read: Callable[[Any], _T | None]) -> _T:
        """One call to the API: its attempts, the waits between them, and one change of key."""
        url = f"{self.base_url}{request.path}"
        refreshed = False
        retry = 0

        while True:
            credential = self._credential()
            outcome: _T | _Failure
            try:
                response = self._http.request(
                    request.method,
                    url,
                    headers=self._headers(credential, request),
                    content=request.body,
                    timeout=self.timeout,
                )
                outcome = _interpret(
                    response.status_code,
                    request.ok,
                    response.headers.get("retry-after"),
                    response.content,
                    read,
                )
            except httpx.TransportError as cause:
                failure = self._network_error(cause)
                failure.__cause__ = cause
                outcome = _Failure(failure, True)

            if not isinstance(outcome, _Failure):
                return outcome
            error = outcome.error
            if self._refreshes(error, credential, refreshed):
                # Not a failure to wait out: get another key and send the request again at once.
                refreshed = True
                self._fetch_key(stale=credential)
                continue
            if not outcome.retried or retry >= self.max_retries:
                raise error
            self._sleep(self._delay(error, retry))
            retry += 1

    def _credential(self) -> str | None:
        """The key to send: the API key, or the publishable key, fetched if there is none yet."""
        if self.mode == "server":
            return self._api_key
        key = self._publishable_key
        if key is not None or self._provider is None:
            return key

        return self._fetch_key(stale=None)

    def _fetch_key(self, stale: str | None) -> str:
        """A key from the provider, to replace ``stale`` if it is still the one in use.

        A thread that waited here while another fetched takes that thread's key. A fetch that
        fails leaves no key, so the next call asks again.
        """
        assert self._provider is not None
        with self._key_lock:
            if stale is not None and self._publishable_key == stale:
                self._publishable_key = None
            if self._publishable_key is None:
                self._publishable_key = _checked_publishable_key(self._provider())

            return self._publishable_key

    def close(self) -> None:
        if self._owns_http:
            self._http.close()

    def __enter__(self) -> Detoxify:
        return self

    def __exit__(self, *_: object) -> None:
        self.close()


class AsyncDetoxify(_Base):
    """The Detoxify API, for asyncio. The same as ``Detoxify``, with ``await analyze(...)``.

    In client mode the function given as ``publishable_key`` may be a coroutine function.

    A store given as ``cache`` should have coroutines for ``get`` and ``set``
    (``AsyncCacheStore``). Each is abandoned after ``cache_timeout`` seconds: a read is then
    a miss and a write is dropped. A store with plain methods works too, but is waited for
    and holds up the event loop meanwhile.
    """

    def __init__(
        self,
        api_key: str | None = FROM_ENVIRONMENT,
        *,
        mode: Mode | None = None,
        publishable_key: str | Callable[[], str | Awaitable[str]] | None = None,
        model: str | None = None,
        base_url: str = DEFAULT_BASE_URL,
        timeout: float = 30.0,
        max_retries: int = 2,
        cache: CacheOptions | AsyncCacheStore | CacheStore | bool | None = True,
        cache_timeout: float = DEFAULT_CACHE_TIMEOUT,
        on_cache_error: CacheErrorHook | None = None,
        split_long_texts: bool = True,
        http_client: httpx.AsyncClient | None = None,
        sleep: Callable[[float], Awaitable[None]] = asyncio.sleep,
    ) -> None:
        super().__init__(
            api_key, mode, publishable_key, model, base_url, timeout, max_retries, cache,
            split_long_texts, cache_timeout, on_cache_error,
        )
        self._http = http_client or httpx.AsyncClient()
        self._owns_http = http_client is None
        self._sleep = sleep
        # Held while a key is fetched, so calls that need one together share one fetch.
        self._key_lock = asyncio.Lock()

    async def create_publishable_key(
        self,
        *,
        expires_in: int | None = None,
        allowed_origins: Iterable[str] | None = None,
        device_key: str | None = None,
        max_units: int | None = None,
        label: str | None = None,
    ) -> PublishableKey:
        """Server mode. Mints a publishable key, as ``Detoxify.create_publishable_key`` does."""
        body = self._mint_request(expires_in, allowed_origins, device_key, max_units, label)

        return await self._call(
            _Request("POST", "/v1/publishable-keys", body, 200), _read_publishable_key
        )

    async def submit(self, text: str, *, environment: str, model: str | None = None) -> Submission:
        """Server mode. Hands a text over to be scored later, as ``Detoxify.submit`` does, and
        returns at once with the id its result will have."""
        model = self._submitting(text, environment, model)

        return await self._call(_submit_request(text, environment, model), _read_submission)

    async def submit_large(
        self, text: str, *, environment: str, model: str | None = None
    ) -> list[Submission]:
        """``submit`` for a text of any length, as ``Detoxify.submit_large`` does: one
        submission per segment, in order; always a list."""
        model = self._submitting(text, environment, model)

        # One at a time, never gathered: an error must stop the segments after it being sent.
        return [
            await self._call(_submit_request(segment, environment, model), _read_submission)
            for segment in segments_of(text, max_text_length_of(model))
        ]

    async def get_result(self, id: str) -> AsyncResult:
        """Server mode. The result of an asynchronous call, by the id ``submit`` answered with,
        as ``Detoxify.get_result`` returns it. A failed result is returned, not raised."""
        return await self._call(self._result_request(id), _read_async_result)

    async def wait_for_result(
        self, id: str, *, timeout: float = DEFAULT_WAIT_TIMEOUT
    ) -> AsyncResult:
        """Server mode. Asks for a result until it is no longer pending, and returns it, as
        ``Detoxify.wait_for_result`` does. Cancelling the task ends the wait.

        If the waits would add up to more than ``timeout`` seconds (default 60), it raises a
        ``DetoxifyError`` of code ``wait_timeout``.
        """
        wait, waited = _FIRST_WAIT_SECONDS, 0.0

        while True:
            result = await self.get_result(id)
            if result.status != "pending":
                return result
            if waited + wait > timeout:
                raise _wait_timeout(waited)
            await self._sleep(wait)
            waited += wait
            wait = min(wait * 2, _LONGEST_WAIT_SECONDS)

    async def analyze(self, text: str, *, model: str | None = None) -> AnalyzeResult:
        """Scores one piece of text. Raises ``DetoxifyError`` (or one of its subclasses).

        ``model`` names the model to score this text with, in place of the client's.

        A text too long for one request is sent in segments (see ``split_long_texts``), and
        each score is the highest among them: a text is as toxic as its worst part. Use
        ``analyze_segments`` for each segment's own scores.
        """
        return _worst_of(await self.analyze_segments(text, model=model))

    async def analyze_segments(self, text: str, *, model: str | None = None) -> list[AnalyzeResult]:
        """Scores a text segment by segment.

        Returns one result for each segment the text was sent in, in order: always a list,
        of one result when the text fits in one request (or ``split_long_texts`` is off).
        Segments are sent one after another; the first error is raised and nothing more is
        sent. ``model`` names the model to score this text with, in place of the client's.
        """
        segments, model = self._segments(text, model)

        # One at a time, never gathered: an error must stop the segments after it being sent.
        return [await self._analyze_one(segment, model) for segment in segments]

    async def _analyze_one(self, text: str, model: str | None) -> AnalyzeResult:
        """One request's worth of text: from the cache, or from the API with retries."""
        store = self._store
        if store is not None:
            key = cache_key(self.base_url, text, model)
            cached = _decode_result(await self._store_call("get", lambda: store.get(key)))
        else:
            key = _memory_key(text, model)
            cached = self._cache.get(key) if self._cache is not None else None
        if cached is not None:
            return cached
        result = await self._call(
            _Request("POST", "/v1/analyze", _analyze_body(text, model), 200), _read_result
        )
        if store is not None:
            # Waited for, up to the limit, so the result is kept by the time the caller has it.
            await self._store_call(
                "set", lambda: store.set(key, _encode_result(result), DEFAULT_CACHE_TTL_SECONDS)
            )
        elif self._cache is not None:
            self._cache.set(key, result)

        return result

    async def _store_call(self, operation: CacheOperation, call: Callable[[], Any]) -> Any:
        """One read or write of the store. It may raise or never answer; neither fails the call."""
        started = time.monotonic()
        try:
            answer = call()
            if not inspect.isawaitable(answer):
                # A store with plain methods: it has answered already, however long it took.
                self._cache_was_slow(started, operation)
                return answer

            return await asyncio.wait_for(answer, self.cache_timeout)
        except asyncio.TimeoutError:
            self._cache_failed(_too_slow(operation), operation)
        except Exception as error:
            self._cache_failed(error, operation)

        return None

    async def _call(self, request: _Request, read: Callable[[Any], _T | None]) -> _T:
        """One call to the API: its attempts, the waits between them, and one change of key."""
        url = f"{self.base_url}{request.path}"
        refreshed = False
        retry = 0

        while True:
            credential = await self._credential()
            outcome: _T | _Failure
            try:
                response = await self._http.request(
                    request.method,
                    url,
                    headers=self._headers(credential, request),
                    content=request.body,
                    timeout=self.timeout,
                )
                outcome = _interpret(
                    response.status_code,
                    request.ok,
                    response.headers.get("retry-after"),
                    response.content,
                    read,
                )
            except httpx.TransportError as cause:
                failure = self._network_error(cause)
                failure.__cause__ = cause
                outcome = _Failure(failure, True)

            if not isinstance(outcome, _Failure):
                return outcome
            error = outcome.error
            if self._refreshes(error, credential, refreshed):
                # Not a failure to wait out: get another key and send the request again at once.
                refreshed = True
                await self._fetch_key(stale=credential)
                continue
            if not outcome.retried or retry >= self.max_retries:
                raise error
            await self._sleep(self._delay(error, retry))
            retry += 1

    async def _credential(self) -> str | None:
        """The key to send: the API key, or the publishable key, fetched if there is none yet."""
        if self.mode == "server":
            return self._api_key
        key = self._publishable_key
        if key is not None or self._provider is None:
            return key

        return await self._fetch_key(stale=None)

    async def _fetch_key(self, stale: str | None) -> str:
        """A key from the provider, to replace ``stale`` if it is still the one in use.

        A call that waited here while another fetched takes that call's key. A fetch that
        fails leaves no key, so the next call asks again.
        """
        assert self._provider is not None
        async with self._key_lock:
            if stale is not None and self._publishable_key == stale:
                self._publishable_key = None
            if self._publishable_key is None:
                key = self._provider()
                if inspect.isawaitable(key):
                    key = await key
                self._publishable_key = _checked_publishable_key(key)

            return self._publishable_key

    async def aclose(self) -> None:
        if self._owns_http:
            await self._http.aclose()

    async def __aenter__(self) -> AsyncDetoxify:
        return self

    async def __aexit__(self, *_: object) -> None:
        await self.aclose()


def _worst_of(results: list[AnalyzeResult]) -> AnalyzeResult:
    """Several segments' results as one: the first's model and each score's highest."""
    first = results[0]
    if len(results) == 1:
        return first

    highest: dict[str, float] = {}
    for field in SCORE_FIELDS:
        # Only the scores the model has: one the first segment lacks stays absent.
        if getattr(first.scores, field) is not None:
            highest[field] = max(
                score for result in results if (score := getattr(result.scores, field)) is not None
            )

    # Results are frozen, so this is a new one and the cache's own are untouched.
    return AnalyzeResult(model=first.model, scores=Scores(**highest))


def _encode(body: dict[str, Any]) -> bytes:
    return json.dumps(body, ensure_ascii=False).encode("utf-8")


def _analyze_body(text: str, model: str | None) -> bytes:
    # No model named is no ``model`` sent: the request it always was.
    return _encode({"text": text} if model is None else {"text": text, "model": model})


def _submit_request(text: str, environment: str, model: str | None) -> _Request:
    body = (
        {"text": text, "environment": environment}
        if model is None
        else {"text": text, "model": model, "environment": environment}
    )

    # Taken, to be answered later (202). Scores at once (a 200) are not what was asked for.
    return _Request("POST", "/v1/analyze", _encode(body), 202)


def _path_segment(id: str) -> str:
    """An id as one segment of a path, whatever it holds: every byte but letters, digits and
    ``-._~`` percent-encoded, so no id can name another path."""
    return quote(id, safe="")


def _wait_timeout(waited: float) -> DetoxifyError:
    return DetoxifyError(
        f"The result was still pending after {waited:g} seconds of waiting.",
        code="wait_timeout",
        status=None,
    )


def _checked_model(model: object) -> str | None:
    """A model's name as given, or None for none; anything else is a mistake in the setup."""
    if model is None:
        return None
    if not isinstance(model, str) or not model:
        raise configuration_error('model must be the name of a model, such as "textdetox".')

    return model


def _memory_key(text: str, model: str | None) -> str:
    """The memory cache's key: one model's result for a text is never another's.

    No model named is the default model, as it is to the API. The model's length comes first
    so that no text can be mistaken for a model and a text.
    """
    model = DEFAULT_MODEL if model is None else model

    return f"{len(model)}:{model}{text}"


def _too_slow(operation: CacheOperation) -> TimeoutError:
    return TimeoutError(f"The cache store's {operation} took too long.")


def _encode_result(result: AnalyzeResult) -> str:
    """A result as a store keeps it: the API's own JSON, and nothing else."""
    # The scores the result has, in the API's order.
    scores = {
        field: score for field in SCORE_FIELDS if (score := getattr(result.scores, field)) is not None
    }

    return json.dumps({"model": result.model, "scores": scores}, separators=(",", ":"))


def _decode_result(value: object) -> AnalyzeResult | None:
    """What a store answered, as a result; None for anything that is not one."""
    if isinstance(value, (bytes, bytearray)):
        # Some drivers answer bytes.
        try:
            value = bytes(value).decode("utf-8")
        except UnicodeDecodeError:
            return None
    if not isinstance(value, str):
        return None
    try:
        return _read_result(json.loads(value))
    except (ValueError, RecursionError):
        return None


def _checked_publishable_key(key: object) -> str:
    """A publishable key as given or fetched, or the reason it cannot be one."""
    if not isinstance(key, str) or not key:
        raise configuration_error("The publishable key must be a str (dtxp_…).")
    if key.startswith(_API_KEY_PREFIX):
        # The key itself is left out of the message: errors end up in logs.
        raise configuration_error(
            "That is an API key, not a publishable key. An API key must never reach a browser or "
            "device: have your server mint a publishable key (create_publishable_key) and send that."
        )

    return key


def _interpret(
    status: int,
    ok: int,
    retry_after_header: str | None,
    content: bytes,
    read: Callable[[Any], _T | None],
) -> _T | _Failure:
    """What one response means: the result, or the error and whether to retry it.

    ``ok`` is the one status that is this call's answer. Any other 2xx is not: scores in
    answer to ``submit``, or a 202 in answer to ``analyze``, is "unexpected" below.
    """
    retry_after = _parse_retry_after(retry_after_header)
    try:
        data: Any = json.loads(content.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        data = None

    if status == ok:
        result = read(data)
        return result if result is not None else _Failure(_unexpected(status, retry_after), False)

    error = data.get("error") if isinstance(data, dict) else None
    if not (isinstance(error, dict) and isinstance(error.get("code"), str) and isinstance(error.get("message"), str)):
        return _Failure(_unexpected(status, retry_after), 502 <= status <= 504)

    code: str = error["code"]
    details = error.get("details")
    help_url = error.get("help_url")

    return _Failure(
        error_class_for(code)(
            error["message"],
            code=code,
            status=status,
            details=[
                ErrorDetail(path=str(detail.get("path")), message=str(detail.get("message")))
                for detail in details
                if isinstance(detail, dict)
            ]
            if isinstance(details, list)
            else None,
            help_url=help_url if isinstance(help_url, str) else None,
            retry_after=retry_after,
        ),
        code in _RETRIED_CODES,
    )


def _read_result(data: Any) -> AnalyzeResult | None:
    """The API's answer to analyze, checked; None when it is not one.

    It must have ``toxicity``, whatever the model, and has whichever of the other scores it
    sent as numbers.
    """
    if not isinstance(data, dict) or not isinstance(data.get("model"), str):
        return None
    scores = data.get("scores")
    if not isinstance(scores, dict):
        return None
    values = {}
    for field in SCORE_FIELDS:
        value = scores.get(field)
        if not isinstance(value, bool) and isinstance(value, (int, float)):
            values[field] = float(value)
        elif field == "toxicity":
            return None

    return AnalyzeResult(model=data["model"], scores=Scores(**values))


def _read_submission(data: Any) -> Submission | None:
    if not isinstance(data, dict):
        return None
    id, status, environment = data.get("id"), data.get("status"), data.get("environment")
    if not (isinstance(id, str) and isinstance(status, str) and isinstance(environment, str)):
        return None

    return Submission(id=id, status=status, environment=environment)


def _read_result_error(data: Any) -> ResultError | None:
    """Why a call could not be scored, checked; None when it does not say."""
    if not isinstance(data, dict):
        return None
    code, message = data.get("code"), data.get("message")
    if not (isinstance(code, str) and isinstance(message, str)):
        return None

    return ResultError(code=code, message=message)


def _read_async_result(data: Any) -> AsyncResult | None:
    if not isinstance(data, dict) or not isinstance(data.get("id"), str):
        return None
    id: str = data["id"]
    status = data.get("status")
    if status == "pending":
        return AsyncResult(id=id, status="pending")
    if status == "completed":
        result = _read_result(data.get("result"))
        return None if result is None else AsyncResult(id=id, status="completed", result=result)
    if status == "failed":
        error = _read_result_error(data.get("error"))
        return None if error is None else AsyncResult(id=id, status="failed", error=error)

    return None


def _read_publishable_key(data: Any) -> PublishableKey | None:
    if not isinstance(data, dict):
        return None
    id, key, expires_at = data.get("id"), data.get("publishable_key"), data.get("expires_at")
    if not (isinstance(id, str) and isinstance(key, str) and isinstance(expires_at, str)):
        return None
    origins, device_key = data.get("allowed_origins"), data.get("device_key")
    max_units, label = data.get("max_units"), data.get("label")

    return PublishableKey(
        id=id,
        key=key,
        expires_at=expires_at,
        allowed_origins=tuple(origin for origin in origins if isinstance(origin, str))
        if isinstance(origins, list)
        else None,
        device_key=device_key if isinstance(device_key, str) else None,
        max_units=max_units if isinstance(max_units, int) and not isinstance(max_units, bool) else None,
        label=label if isinstance(label, str) else None,
    )


def _unexpected(status: int, retry_after: int | None) -> DetoxifyError:
    return DetoxifyError(
        f"The API answered with an unexpected response (HTTP {status}).",
        code="unexpected_response",
        status=status,
        retry_after=retry_after,
    )


def _parse_retry_after(value: str | None) -> int | None:
    """Retry-After in seconds, from either form it may take (seconds, or an HTTP date)."""
    if value is None or not value.strip():
        return None
    if value.strip().isdigit():
        return int(value.strip())
    try:
        at = parsedate_to_datetime(value)
    except (TypeError, ValueError):
        return None
    if at.tzinfo is None:
        at = at.replace(tzinfo=timezone.utc)

    return max(0, math.ceil((at - datetime.now(timezone.utc)).total_seconds()))
