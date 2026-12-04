from __future__ import annotations

import asyncio
import json
import math
import os
import platform
import random
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
from typing import Any, Awaitable, Callable, Union

import httpx

from ._errors import DetoxifyError, ErrorDetail, NetworkError, error_class_for
from ._lru import CacheOptions, LRUCache
from ._segments import segments_of
from ._version import __version__

DEFAULT_BASE_URL = "https://api.detoxify.sh"

SCORE_FIELDS = ("toxicity", "severe_toxicity", "obscene", "threat", "insult", "identity_attack")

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
    """Probabilities from 0 to 1 that the text is each of these."""

    toxicity: float
    severe_toxicity: float
    obscene: float
    threat: float
    insult: float
    identity_attack: float


@dataclass(frozen=True)
class AnalyzeResult:
    #: The model that produced the scores.
    model: str
    scores: Scores


class _FromEnvironment:
    def __repr__(self) -> str:
        return "<DETOXIFY_API_KEY>"


#: The default for ``api_key``: read ``DETOXIFY_API_KEY``.
FROM_ENVIRONMENT: Any = _FromEnvironment()

_Outcome = Union[AnalyzeResult, "tuple[DetoxifyError, bool]"]


class _Base:
    def __init__(
        self,
        api_key: str | None,
        base_url: str,
        timeout: float,
        max_retries: int,
        cache: CacheOptions | bool | None,
        split_long_texts: bool,
    ) -> None:
        if api_key is FROM_ENVIRONMENT:
            api_key = os.environ.get("DETOXIFY_API_KEY") or None
        self._api_key = api_key or None
        self.base_url = base_url.rstrip("/")
        self.timeout = timeout
        self.max_retries = max_retries
        self.split_long_texts = split_long_texts
        self._cache: LRUCache[str, AnalyzeResult] | None = (
            None if cache is None or cache is False else LRUCache(None if cache is True else cache)
        )

    def __repr__(self) -> str:
        return f"{type(self).__name__}(base_url={self.base_url!r})"

    def _segments(self, text: str) -> list[str]:
        """The texts to send for this one, in order: one request's worth each."""
        if not isinstance(text, str):
            raise TypeError("analyze() takes the text to analyze, as a str.")

        return segments_of(text) if self.split_long_texts else [text]

    def _request(self, text: str) -> tuple[str, dict[str, str], bytes]:
        headers = {
            "accept": "application/json",
            "content-type": "application/json",
            "user-agent": f"detoxify-sh-python/{__version__} (python/{platform.python_version()})",
        }
        if self._api_key:
            headers["authorization"] = f"Bearer {self._api_key}"

        return (
            f"{self.base_url}/v1/analyze",
            headers,
            json.dumps({"text": text}, ensure_ascii=False).encode("utf-8"),
        )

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

    A text longer than the API takes in one request (``MAX_TEXT_LENGTH``) is sent as several,
    cut between sentences where it can be. Each segment is a request of its own, and is
    charged as one. With ``split_long_texts=False`` a long text is sent whole and the API
    refuses it (``InvalidRequestError``).
    """

    def __init__(
        self,
        api_key: str | None = FROM_ENVIRONMENT,
        *,
        base_url: str = DEFAULT_BASE_URL,
        timeout: float = 30.0,
        max_retries: int = 2,
        cache: CacheOptions | bool | None = True,
        split_long_texts: bool = True,
        http_client: httpx.Client | None = None,
        sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        super().__init__(api_key, base_url, timeout, max_retries, cache, split_long_texts)
        self._http = http_client or httpx.Client()
        self._owns_http = http_client is None
        self._sleep = sleep

    def analyze(self, text: str) -> AnalyzeResult:
        """Scores one piece of text. Raises ``DetoxifyError`` (or one of its subclasses).

        A text too long for one request is sent in segments (see ``split_long_texts``), and
        each score is the highest among them: a text is as toxic as its worst part. Use
        ``analyze_segments`` for each segment's own scores.
        """
        return _worst_of(self.analyze_segments(text))

    def analyze_segments(self, text: str) -> list[AnalyzeResult]:
        """Scores a text segment by segment.

        Returns one result for each segment the text was sent in, in order: always a list,
        of one result when the text fits in one request (or ``split_long_texts`` is off).
        Segments are sent one after another; the first error is raised and nothing more is
        sent.
        """
        return [self._analyze_one(segment) for segment in self._segments(text)]

    def _analyze_one(self, text: str) -> AnalyzeResult:
        """One request's worth of text: from the cache, or from the API with retries."""
        url, headers, body = self._request(text)
        cached = self._cache.get(text) if self._cache is not None else None
        if cached is not None:
            return cached
        retry = 0

        while True:
            try:
                response = self._http.post(url, headers=headers, content=body, timeout=self.timeout)
                outcome = _interpret(response.status_code, response.headers.get("retry-after"), response.content)
            except httpx.TransportError as cause:
                failure = self._network_error(cause)
                failure.__cause__ = cause
                outcome = (failure, True)

            if isinstance(outcome, AnalyzeResult):
                if self._cache is not None:
                    self._cache.set(text, outcome)
                return outcome
            error, retried = outcome
            if not retried or retry >= self.max_retries:
                raise error
            self._sleep(self._delay(error, retry))
            retry += 1

    def close(self) -> None:
        if self._owns_http:
            self._http.close()

    def __enter__(self) -> Detoxify:
        return self

    def __exit__(self, *_: object) -> None:
        self.close()


class AsyncDetoxify(_Base):
    """The Detoxify API, for asyncio. The same as ``Detoxify``, with ``await analyze(...)``."""

    def __init__(
        self,
        api_key: str | None = FROM_ENVIRONMENT,
        *,
        base_url: str = DEFAULT_BASE_URL,
        timeout: float = 30.0,
        max_retries: int = 2,
        cache: CacheOptions | bool | None = True,
        split_long_texts: bool = True,
        http_client: httpx.AsyncClient | None = None,
        sleep: Callable[[float], Awaitable[None]] = asyncio.sleep,
    ) -> None:
        super().__init__(api_key, base_url, timeout, max_retries, cache, split_long_texts)
        self._http = http_client or httpx.AsyncClient()
        self._owns_http = http_client is None
        self._sleep = sleep

    async def analyze(self, text: str) -> AnalyzeResult:
        """Scores one piece of text. Raises ``DetoxifyError`` (or one of its subclasses).

        A text too long for one request is sent in segments (see ``split_long_texts``), and
        each score is the highest among them: a text is as toxic as its worst part. Use
        ``analyze_segments`` for each segment's own scores.
        """
        return _worst_of(await self.analyze_segments(text))

    async def analyze_segments(self, text: str) -> list[AnalyzeResult]:
        """Scores a text segment by segment.

        Returns one result for each segment the text was sent in, in order: always a list,
        of one result when the text fits in one request (or ``split_long_texts`` is off).
        Segments are sent one after another; the first error is raised and nothing more is
        sent.
        """
        # One at a time, never gathered: an error must stop the segments after it being sent.
        return [await self._analyze_one(segment) for segment in self._segments(text)]

    async def _analyze_one(self, text: str) -> AnalyzeResult:
        """One request's worth of text: from the cache, or from the API with retries."""
        url, headers, body = self._request(text)
        cached = self._cache.get(text) if self._cache is not None else None
        if cached is not None:
            return cached
        retry = 0

        while True:
            try:
                response = await self._http.post(url, headers=headers, content=body, timeout=self.timeout)
                outcome = _interpret(response.status_code, response.headers.get("retry-after"), response.content)
            except httpx.TransportError as cause:
                failure = self._network_error(cause)
                failure.__cause__ = cause
                outcome = (failure, True)

            if isinstance(outcome, AnalyzeResult):
                if self._cache is not None:
                    self._cache.set(text, outcome)
                return outcome
            error, retried = outcome
            if not retried or retry >= self.max_retries:
                raise error
            await self._sleep(self._delay(error, retry))
            retry += 1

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

    # Results are frozen, so this is a new one and the cache's own are untouched.
    return AnalyzeResult(
        model=first.model,
        scores=Scores(**{field: max(getattr(result.scores, field) for result in results) for field in SCORE_FIELDS}),
    )


def _interpret(status: int, retry_after_header: str | None, content: bytes) -> _Outcome:
    """What one response means: the result, or the error and whether to retry it."""
    retry_after = _parse_retry_after(retry_after_header)
    try:
        data: Any = json.loads(content.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        data = None

    if status == 200:
        result = _read_result(data)
        return result if result else (_unexpected(status, retry_after), False)

    error = data.get("error") if isinstance(data, dict) else None
    if not (isinstance(error, dict) and isinstance(error.get("code"), str) and isinstance(error.get("message"), str)):
        return (_unexpected(status, retry_after), 502 <= status <= 504)

    code: str = error["code"]
    details = error.get("details")
    help_url = error.get("help_url")

    return (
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
    if not isinstance(data, dict) or not isinstance(data.get("model"), str):
        return None
    scores = data.get("scores")
    if not isinstance(scores, dict):
        return None
    values = {}
    for field in SCORE_FIELDS:
        value = scores.get(field)
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            return None
        values[field] = float(value)

    return AnalyzeResult(model=data["model"], scores=Scores(**values))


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
