"""What an asynchronous call needs that is not a request: the id a text's result has, and
checking that a webhook delivery is genuine. Neither needs a client, a key or a mode, so both
are plain functions."""

from __future__ import annotations

import hashlib
import hmac
import json
import re
import time
from dataclasses import dataclass
from typing import Any, Iterable, Mapping, Protocol, Union, cast

from ._client import AnalyzeResult, ResultError, _read_result, _read_result_error
from ._errors import DetoxifyError, configuration_error
from ._store import DEFAULT_MODEL

#: How far a delivery's timestamp may be from now unless told otherwise, in seconds.
DEFAULT_WEBHOOK_TOLERANCE = 300

# The code points the API treats as whitespace when it cleans a text: JavaScript's, listed
# here and not left to str.strip, str.split or \s, none of which is the same set, so that it
# is the same list every client carries.
_WHITESPACE = frozenset(
    chr(point)
    for point in (
        0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004,
        0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000,
        0xFEFF,
    )
)  # fmt: skip

# Decimal digits only: ``str.isdigit`` and ``\d`` take other scripts' digits too.
_DIGITS = re.compile(r"[0-9]+")


@dataclass(frozen=True)
class WebhookEvent:
    """What a delivery says happened: a result is ready, or the call could not be scored."""

    #: This delivery's id, the same on every retry: drop one you have already handled.
    id: str
    #: ``analysis.completed`` or ``analysis.failed``; or a type newer than this client, as sent.
    type: str
    #: When the result was ready, ISO 8601.
    created: str
    #: The environment the call named.
    environment: str
    #: The id the call was answered with (``Submission.id``).
    result_id: str
    #: The scores, on ``analysis.completed``: what ``analyze`` would have answered.
    result: AnalyzeResult | None = None
    #: Why, on ``analysis.failed``.
    error: ResultError | None = None


class _HasItems(Protocol):
    def items(self) -> Iterable[tuple[Any, Any]]: ...


#: The headers of a request, however the framework at hand holds them: a dict or another
#: mapping (Flask's, Django's and Starlette's ``request.headers``, ``http.server``'s
#: ``self.headers``), or a list of name and value pairs (ASGI's, as bytes). A value may be a
#: list, of which the first is read.
WebhookHeaders = Union[Mapping[Any, Any], _HasItems, Iterable[tuple[Any, Any]]]


def _cleaned(text: str) -> str:
    """A text as the API cleans it before it measures, scores or names it: no whitespace at
    either end, and each run of whitespace inside as one space."""
    out: list[str] = []
    pending = False
    for character in text:
        if character in _WHITESPACE:
            pending = bool(out)
        else:
            if pending:
                out.append(" ")
                pending = False
            out.append(character)

    return "".join(out)


def result_id(text: str, model: str | None = None) -> str:
    """The id the result of scoring ``text`` with ``model`` has: what ``submit`` answers with
    for them, computed here without a request.

    With it you can tell which text a webhook's delivery is about without keeping the ids you
    were given. It is the SHA-256, in hex, of the model's name, a zero byte and the text as
    the API cleans it. No model named is the default model (``original``).
    """
    if not isinstance(text, str):
        raise TypeError("result_id() takes the text, as a str.")
    if model is not None and not isinstance(model, str):
        raise TypeError("result_id() takes the model's name, as a str.")
    name = DEFAULT_MODEL if model is None else model

    return hashlib.sha256(f"{name}\0{_cleaned(text)}".encode("utf-8")).hexdigest()


def _invalid(message: str) -> DetoxifyError:
    return DetoxifyError(
        f"This is not a genuine webhook delivery: {message}.", code="invalid_webhook", status=None
    )


def _text(value: object) -> str | None:
    """A header's name or value as a str; servers that have not decoded them hold bytes."""
    if isinstance(value, str):
        return value
    if isinstance(value, (bytes, bytearray)):
        return bytes(value).decode("latin-1")

    return None


def _header(headers: WebhookHeaders, name: str) -> str | None:
    items = getattr(headers, "items", None)
    pairs = cast(Iterable[Any], items() if callable(items) else headers)
    for pair in pairs:
        try:
            given, value = pair
        except (TypeError, ValueError):
            continue
        given = _text(given)
        if given is None or given.lower() != name:
            continue
        if isinstance(value, (list, tuple)):
            # A header that came more than once.
            value = value[0] if value else None
        found = _text(value)
        if found is not None:
            return found

    return None


def verify_webhook(
    secret: str,
    headers: WebhookHeaders,
    body: str | bytes | bytearray | memoryview,
    *,
    tolerance: float = DEFAULT_WEBHOOK_TOLERANCE,
    now: float | None = None,
) -> WebhookEvent:
    """Checks that a request to your webhook came from us, and returns what it says.

    ``secret`` is the webhook's secret (``whsec_…``), as the console showed it. ``headers``
    are the request's. ``body`` is the request's body exactly as it arrived, as bytes or a
    str, before any JSON parsing: a body parsed and written out again is not the body that
    was signed. ``tolerance`` is how far the delivery's timestamp may be from now, in seconds
    (default 300). ``now`` is the present time in seconds since 1970, for tests; the default
    is the clock.

    Raises a ``DetoxifyError`` of code ``invalid_webhook`` if the signature is not ours, the
    delivery is older than the tolerance (someone sending an old one again), or the body is
    not an event. Answer those with a 400, and anything this returns with a 2xx.
    """
    if not isinstance(secret, str) or not secret:
        raise configuration_error("verify_webhook() needs the webhook's secret (whsec_…).")
    if isinstance(body, str):
        # A str that cannot be UTF-8 (a lone surrogate) is signed as nobody signed it.
        raw = body.encode("utf-8", "surrogatepass")
    elif isinstance(body, (bytes, bytearray, memoryview)):
        raw = bytes(body)
    else:
        raise TypeError("verify_webhook() takes the request's body as it arrived: bytes or a str.")

    id = _header(headers, "webhook-id")
    timestamp = _header(headers, "webhook-timestamp")
    signature = _header(headers, "webhook-signature")
    if id is None or timestamp is None or signature is None:
        raise _invalid("a webhook-id, webhook-timestamp or webhook-signature header is missing")
    if not _DIGITS.fullmatch(timestamp):
        raise _invalid("its timestamp is not a whole number")
    try:
        sent = int(timestamp)
    except ValueError:
        # Python refuses to read a number of thousands of digits; it is no time anyway.
        raise _invalid("its timestamp is too far from now") from None
    if abs((int(time.time()) if now is None else now) - sent) > tolerance:
        raise _invalid("its timestamp is too far from now")

    signed = f"{id}.{timestamp}.".encode("utf-8", "surrogatepass") + raw
    digest = hmac.new(secret.encode("utf-8", "surrogatepass"), signed, hashlib.sha256).hexdigest()
    expected = f"v1={digest}".encode("ascii")
    genuine = False
    versioned = False
    # Every entry is compared, and each in constant time, so the time taken says nothing of
    # which entry matched or where one differed.
    for entry in signature.split(" "):
        if not entry.startswith("v1="):
            continue
        versioned = True
        if hmac.compare_digest(entry.encode("utf-8", "surrogatepass"), expected):
            genuine = True
    if not versioned:
        raise _invalid("its signature header has no v1 signature")
    if not genuine:
        raise _invalid("its signature does not match")

    event = _read_event(raw)
    if event is None:
        raise _invalid("its body is not an event")

    return event


def _read_event(raw: bytes) -> WebhookEvent | None:
    try:
        data: Any = json.loads(raw.decode("utf-8"))
    except (ValueError, RecursionError):
        return None
    if not isinstance(data, dict):
        return None
    fields = [data.get(name) for name in ("id", "type", "created", "environment", "result_id")]
    if not all(isinstance(field, str) for field in fields):
        return None
    id, type, created, environment, result = cast("list[str]", fields)

    return WebhookEvent(
        id=id,
        type=type,
        created=created,
        environment=environment,
        result_id=result,
        result=_read_result(data.get("result")),
        error=_read_result_error(data.get("error")),
    )
