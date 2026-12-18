"""Plays every case in conformance/cases.json against both clients.

The rules for a runner are at the top of that file.
"""

from __future__ import annotations

import asyncio
import dataclasses
import json
import re
import socket
from typing import Any

import httpx
import pytest

import detoxify_sh
from conftest import CASES

API_KEY: str = CASES["apiKey"]
USER_AGENT = re.compile(CASES["userAgent"])


def closed_port() -> int:
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return int(probe.getsockname()[1])


class Keys:
    """What a case's key function hands out: its keys in order, the last repeating."""

    def __init__(self, keys: list[str]) -> None:
        self.keys = keys
        self.fetches = 0

    def __call__(self) -> str:
        self.fetches += 1
        return self.keys[min(self.fetches, len(self.keys)) - 1]

    async def later(self) -> str:
        return self()


def keys_of(case: dict[str, Any]) -> Keys | None:
    keys = case["client"].get("publishableKeys")
    return Keys(keys) if keys else None


def options(case: dict[str, Any], server_url: str, keys: Any) -> dict[str, Any]:
    client = case["client"]
    chosen: dict[str, Any] = {
        "base_url": f"http://127.0.0.1:{closed_port()}"
        if case.get("connect") == "refused"
        else f"{server_url}/case/{case['name']}",
    }
    if "apiKey" in client:
        chosen["api_key"] = client["apiKey"]
    if "maxRetries" in client:
        chosen["max_retries"] = client["maxRetries"]
    if "timeoutMs" in client:
        chosen["timeout"] = client["timeoutMs"] / 1000
    if "splitLongTexts" in client:
        chosen["split_long_texts"] = client["splitLongTexts"]
    if "mode" in client:
        chosen["mode"] = client["mode"]
    if "model" in client:
        chosen["model"] = client["model"]
    if keys is not None:
        chosen["publishable_key"] = keys
    elif "publishableKey" in client:
        chosen["publishable_key"] = client["publishableKey"]
    return chosen


def mint_options(case: dict[str, Any]) -> dict[str, Any]:
    names = {
        "expiresIn": "expires_in",
        "allowedOrigins": "allowed_origins",
        "deviceKey": "device_key",
        "maxUnits": "max_units",
        "label": "label",
    }
    return {names[name]: value for name, value in case["params"].items()}


def call_options(case: dict[str, Any]) -> dict[str, Any]:
    """The options of the one call: its model, when the case names one."""
    call = case.get("call", {})
    return {"model": call["model"]} if "model" in call else {}


def text_of(case: dict[str, Any]) -> str:
    """A case's text: its ``text``, then each of its ``repeat`` runs."""
    return case.get("text", "") + "".join(run["unit"] * run["times"] for run in case.get("repeat", []))


def units(text: str) -> int:
    """A text's length in UTF-16 code units."""
    return len(text.encode("utf-16-le")) // 2


def shown_result(result: detoxify_sh.AnalyzeResult) -> dict[str, Any]:
    # A score the model does not return is None here and absent in the cases.
    scores = {name: score for name, score in dataclasses.asdict(result.scores).items() if score is not None}
    return {"model": result.model, "scores": scores}


def shown(result: Any) -> Any:
    """What analyze or analyze_segments returned, as the cases write it."""
    if isinstance(result, detoxify_sh.PublishableKey):
        return {
            "id": result.id,
            "key": result.key,
            "expiresAt": result.expires_at,
            "allowedOrigins": None if result.allowed_origins is None else list(result.allowed_origins),
            "deviceKey": result.device_key,
            "maxUnits": result.max_units,
            "label": result.label,
        }
    return [shown_result(each) for each in result] if isinstance(result, list) else shown_result(result)


def secrets_of(case: dict[str, Any]) -> list[str]:
    """Every key the case uses: none may appear in an error."""
    client = case["client"]
    return [API_KEY, *client.get("publishableKeys", []), *filter(None, [client.get("publishableKey")])]


def check(
    case: dict[str, Any], outcome: dict[str, Any], delays: list[float], server_url: str, keys: Keys | None
) -> None:
    expected = case["expect"]

    if "results" in expected:
        assert outcome == {"result": expected["results"]}
    elif "publishableKey" in expected:
        assert outcome == {"result": expected["publishableKey"]}
    elif "result" in expected:
        assert outcome == {"result": expected["result"]}
    else:
        want = expected["error"]
        error = outcome["error"]
        assert isinstance(error, getattr(detoxify_sh, want["class"]))
        assert type(error).__name__ == want["class"]
        assert {
            "code": error.code,
            "status": error.status,
            "helpUrl": error.help_url,
            "details": [dataclasses.asdict(detail) for detail in error.details]
            if error.details is not None
            else None,
            "retryAfter": error.retry_after,
        } == {key: want[key] for key in ("code", "status", "helpUrl", "details", "retryAfter")}
        if "message" in want:
            assert str(error) == want["message"]
        for secret in secrets_of(case):
            assert secret not in str(error) and secret not in repr(error)

    planned = expected.get("delays", [])
    assert len(delays) == len(planned)
    for retry, (actual, want_delay) in enumerate(zip(delays, planned)):
        if want_delay == "backoff":
            assert 0.25 * 2**retry <= actual <= 0.75 * 2**retry
        else:
            assert actual == want_delay

    requests = httpx.get(f"{server_url}/_requests/{case['name']}").json()
    if expected["attempts"] is not None:
        assert len(requests) == expected["attempts"]
    if "keyFetches" in expected:
        assert keys is not None and keys.fetches == expected["keyFetches"]
    if "authorizations" in expected:
        assert [request["headers"].get("authorization") for request in requests] == expected["authorizations"]
    if "authorization" in expected.get("request", {}):
        assert requests[0]["headers"].get("authorization") == expected["request"]["authorization"]
    text = text_of(case)
    sent = [json.loads(request["body"]) for request in requests]
    minting = case.get("method") == "createPublishableKey"
    # The model in force: the call's, else the client's, else none, and then none is sent.
    model = case.get("call", {}).get("model", case["client"].get("model"))
    if not minting:
        assert [body.get("model") for body in sent] == expected.get("models", [model] * len(sent))
    for request, body in zip(requests, sent):
        assert request["method"] == "POST"
        assert request["path"] == ("/v1/publishable-keys" if minting else "/v1/analyze")
        assert request["headers"]["content-type"].startswith("application/json")
        assert USER_AGENT.match(request["headers"]["user-agent"])
        # This client signs no device proofs, so it must never claim one.
        assert "dpop" not in request["headers"]
        if minting:
            assert body == expected.get("request", {}).get("body", {})
            continue
        assert sorted(body) == (["text"] if model is None else ["model", "text"])
        assert "segments" in expected or body["text"] == text
    if "segments" in expected:
        assert [units(body["text"]) for body in sent] == expected["segments"]
        assert text.startswith("".join(body["text"] for body in sent))


@pytest.fixture
def prepared(monkeypatch: pytest.MonkeyPatch, server_url: str, request: pytest.FixtureRequest) -> dict[str, Any]:
    case: dict[str, Any] = request.param
    httpx.delete(f"{server_url}/_requests/{case['name']}")
    monkeypatch.delenv("DETOXIFY_API_KEY", raising=False)
    for name, value in case.get("env", {}).items():
        monkeypatch.setenv(name, value)
    return case


# What a case may need of a client beyond the common surface. This one signs no device proofs:
# that takes P-256, which Python's standard library does not have.
CAPABILITIES: frozenset[str] = frozenset()

ALL = [
    pytest.param(
        case,
        id=case["name"],
        marks=[pytest.mark.skip(reason=f"needs {', '.join(case['requires'])}")]
        if not CAPABILITIES.issuperset(case.get("requires", []))
        else [],
    )
    for case in CASES["cases"]
]


def test_carries_the_apis_longest_text() -> None:
    assert detoxify_sh.MAX_TEXT_LENGTH == CASES["maxTextLength"]
    assert dict(detoxify_sh.MAX_TEXT_LENGTHS) == CASES["maxTextLengths"]


@pytest.mark.parametrize("prepared", ALL, indirect=True)
def test_sync(prepared: dict[str, Any], server_url: str) -> None:
    delays: list[float] = []
    keys = keys_of(prepared)

    # Making the client is part of the case: a setup the client refuses is its outcome.
    def run() -> dict[str, Any]:
        try:
            with detoxify_sh.Detoxify(**options(prepared, server_url, keys), sleep=delays.append) as client:
                if prepared.get("method") == "createPublishableKey":
                    return {"result": shown(client.create_publishable_key(**mint_options(prepared)))}
                call = client.analyze_segments if prepared.get("method") == "analyzeSegments" else client.analyze
                return {"result": shown(call(text_of(prepared), **call_options(prepared)))}
        except detoxify_sh.DetoxifyError as error:
            return {"error": error}

    check(prepared, run(), delays, server_url, keys)


@pytest.mark.parametrize("prepared", ALL, indirect=True)
def test_async(prepared: dict[str, Any], server_url: str) -> None:
    delays: list[float] = []
    keys = keys_of(prepared)

    async def record(seconds: float) -> None:
        delays.append(seconds)

    async def run() -> dict[str, Any]:
        try:
            async with detoxify_sh.AsyncDetoxify(
                **options(prepared, server_url, keys and keys.later), sleep=record
            ) as client:
                if prepared.get("method") == "createPublishableKey":
                    return {"result": shown(await client.create_publishable_key(**mint_options(prepared)))}
                call = client.analyze_segments if prepared.get("method") == "analyzeSegments" else client.analyze
                return {"result": shown(await call(text_of(prepared), **call_options(prepared)))}
        except detoxify_sh.DetoxifyError as error:
            return {"error": error}

    check(prepared, asyncio.run(run()), delays, server_url, keys)
