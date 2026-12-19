"""Plays conformance/webhooks.json: what every client must do with no request at all, a
result's id and checking a delivery. Its ``$comment`` is the specification."""

from __future__ import annotations

import dataclasses
import json
from email.message import Message
from typing import Any

import httpx
import pytest

import detoxify_sh
from conftest import CONFORMANCE

VECTORS: dict[str, Any] = json.loads((CONFORMANCE / "webhooks.json").read_text("utf-8"))
FIRST: dict[str, Any] = VECTORS["verifications"][0]


def named(vectors: list[dict[str, Any]]) -> list[Any]:
    return [pytest.param(vector, id=vector.get("name", str(index))) for index, vector in enumerate(vectors)]


def shown(event: detoxify_sh.WebhookEvent) -> dict[str, Any]:
    """An event as the vectors write it: what it does not have is absent, not None."""
    shown: dict[str, Any] = {
        "id": event.id,
        "type": event.type,
        "created": event.created,
        "environment": event.environment,
        "resultId": event.result_id,
    }
    if event.result is not None:
        scores = dataclasses.asdict(event.result.scores)
        shown["result"] = {
            "model": event.result.model,
            "scores": {name: score for name, score in scores.items() if score is not None},
        }
    if event.error is not None:
        shown["error"] = dataclasses.asdict(event.error)
    return shown


def options(vector: dict[str, Any]) -> dict[str, Any]:
    chosen: dict[str, Any] = {"now": vector["now"]}
    if "toleranceSeconds" in vector:
        chosen["tolerance"] = vector["toleranceSeconds"]
    return chosen


def test_lists_the_whitespace_the_file_lists() -> None:
    from detoxify_sh import _webhooks

    assert sorted(ord(character) for character in _webhooks._WHITESPACE) == VECTORS["whitespace"]


@pytest.mark.parametrize("vector", named(VECTORS["resultIds"]))
def test_result_id(vector: dict[str, Any]) -> None:
    assert detoxify_sh.result_id(vector["text"], vector["model"]) == vector["id"]
    if vector["model"] is None:
        assert detoxify_sh.result_id(vector["text"]) == vector["id"]


def test_result_id_takes_only_a_str() -> None:
    with pytest.raises(TypeError):
        detoxify_sh.result_id(5)  # type: ignore[arg-type]
    with pytest.raises(TypeError):
        detoxify_sh.result_id(b"hello")  # type: ignore[arg-type]


@pytest.mark.parametrize("vector", named(VECTORS["verifications"]))
def test_verify_webhook(vector: dict[str, Any]) -> None:
    def verify() -> detoxify_sh.WebhookEvent:
        return detoxify_sh.verify_webhook(vector["secret"], vector["headers"], vector["body"], **options(vector))

    if vector["valid"]:
        assert shown(verify()) == vector["event"]
        return

    with pytest.raises(detoxify_sh.DetoxifyError) as raised:
        verify()
    error = raised.value
    assert type(error) is detoxify_sh.DetoxifyError
    assert (error.code, error.status) == ("invalid_webhook", None)
    # Nothing an attacker could use, or a log should not hold.
    assert vector["secret"] not in str(error) and vector["secret"] not in repr(error)


@pytest.mark.parametrize("vector", named(VECTORS["signatures"]))
def test_accepts_each_signature_of_the_vectors(vector: dict[str, Any]) -> None:
    headers = {
        "webhook-id": vector["id"],
        "webhook-timestamp": str(vector["timestamp"]),
        "webhook-signature": vector["signature"],
    }
    try:
        detoxify_sh.verify_webhook(vector["secret"], headers, vector["body"], now=vector["timestamp"])
    except detoxify_sh.DetoxifyError as error:
        # Genuine: whether it is also an event is the body's affair.
        assert "is not an event" in str(error)

    # And nothing else is the signature: one character of it changed is refused as a signature.
    last = "0" if vector["signature"][-1] != "0" else "1"
    headers["webhook-signature"] = vector["signature"][:-1] + last
    with pytest.raises(detoxify_sh.DetoxifyError, match="signature does not match"):
        detoxify_sh.verify_webhook(vector["secret"], headers, vector["body"], now=vector["timestamp"])


def test_takes_the_body_as_bytes_and_the_headers_however_they_are_held() -> None:
    secret, headers, body, event = FIRST["secret"], FIRST["headers"], FIRST["body"], FIRST["event"]
    raw = body.encode("utf-8")
    at = {"now": FIRST["now"]}

    def verify(headers: Any, body: Any) -> dict[str, Any]:
        return shown(detoxify_sh.verify_webhook(secret, headers, body, **at))

    # The body as bytes, as a server that has not decoded it holds it.
    assert verify(headers, raw) == event
    assert verify(headers, bytearray(raw)) == event
    assert verify(headers, memoryview(raw)) == event
    # Headers as an HTTP library holds them, and as http.server does.
    assert verify(httpx.Headers(headers), body) == event
    message = Message()
    for name, value in headers.items():
        message[name.title()] = value
    assert verify(message, raw) == event
    # As ASGI holds them: pairs of bytes. And as a list for a header that came twice.
    assert verify([(name.encode(), value.encode()) for name, value in headers.items()], raw) == event
    assert verify({name: [value] for name, value in headers.items()}, body) == event


def test_the_event_is_typed_and_frozen() -> None:
    event = detoxify_sh.verify_webhook(FIRST["secret"], FIRST["headers"], FIRST["body"], now=FIRST["now"])
    assert isinstance(event.result, detoxify_sh.AnalyzeResult) and event.error is None
    with pytest.raises(dataclasses.FrozenInstanceError):
        event.id = "another"  # type: ignore[misc]


def test_uses_the_clock_when_not_told_the_time_so_an_old_delivery_is_refused(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from detoxify_sh import _webhooks

    monkeypatch.setattr(_webhooks.time, "time", lambda: FIRST["now"] + 301.5)
    with pytest.raises(detoxify_sh.DetoxifyError) as raised:
        detoxify_sh.verify_webhook(FIRST["secret"], FIRST["headers"], FIRST["body"])
    assert raised.value.code == "invalid_webhook"
    assert "timestamp" in str(raised.value)

    monkeypatch.setattr(_webhooks.time, "time", lambda: FIRST["now"] + 0.5)
    assert detoxify_sh.verify_webhook(FIRST["secret"], FIRST["headers"], FIRST["body"]).id == FIRST["event"]["id"]


def test_refuses_to_check_anything_without_a_secret() -> None:
    for secret in ("", None, b"whsec_bytes"):
        with pytest.raises(detoxify_sh.DetoxifyError) as raised:
            detoxify_sh.verify_webhook(secret, FIRST["headers"], FIRST["body"], now=FIRST["now"])  # type: ignore[arg-type]
        assert raised.value.code == "invalid_configuration"


def test_refuses_a_body_already_parsed() -> None:
    with pytest.raises(TypeError):
        detoxify_sh.verify_webhook(
            FIRST["secret"], FIRST["headers"], json.loads(FIRST["body"]), now=FIRST["now"]
        )


def test_a_timestamp_in_another_scripts_digits_is_not_a_whole_number() -> None:
    headers = {**FIRST["headers"], "webhook-timestamp": "١٧٩٨٨٠٤٨٠٠"}
    with pytest.raises(detoxify_sh.DetoxifyError, match="not a whole number"):
        detoxify_sh.verify_webhook(FIRST["secret"], headers, FIRST["body"], now=FIRST["now"])
    headers["webhook-timestamp"] = "1798804800\n"
    with pytest.raises(detoxify_sh.DetoxifyError, match="not a whole number"):
        detoxify_sh.verify_webhook(FIRST["secret"], headers, FIRST["body"], now=FIRST["now"])
    headers["webhook-timestamp"] = "9" * 5000
    with pytest.raises(detoxify_sh.DetoxifyError, match="too far from now"):
        detoxify_sh.verify_webhook(FIRST["secret"], headers, FIRST["body"], now=FIRST["now"])
