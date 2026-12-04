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


def options(case: dict[str, Any], server_url: str, delays: list[float]) -> dict[str, Any]:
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
    return chosen


def text_of(case: dict[str, Any]) -> str:
    """A case's text: its ``text``, then each of its ``repeat`` runs."""
    return case["text"] + "".join(run["unit"] * run["times"] for run in case.get("repeat", []))


def units(text: str) -> int:
    """A text's length in UTF-16 code units."""
    return len(text.encode("utf-16-le")) // 2


def shown(result: Any) -> Any:
    """What analyze or analyze_segments returned, as the cases write it."""
    return [dataclasses.asdict(each) for each in result] if isinstance(result, list) else dataclasses.asdict(result)


def outcome_of(call: Any) -> dict[str, Any]:
    try:
        result = call()
    except detoxify_sh.DetoxifyError as error:
        return {"error": error}
    return {"result": shown(result)}


def check(case: dict[str, Any], outcome: dict[str, Any], delays: list[float], server_url: str) -> None:
    expected = case["expect"]

    if "results" in expected:
        assert outcome == {"result": expected["results"]}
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
        assert API_KEY not in str(error) and API_KEY not in repr(error)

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
    text = text_of(case)
    sent = [json.loads(request["body"]) for request in requests]
    for request, body in zip(requests, sent):
        assert request["method"] == "POST"
        assert request["path"] == "/v1/analyze"
        assert request["headers"]["content-type"].startswith("application/json")
        assert USER_AGENT.match(request["headers"]["user-agent"])
        assert list(body) == ["text"]
        assert "segments" in expected or body["text"] == text
    if "segments" in expected:
        assert [units(body["text"]) for body in sent] == expected["segments"]
        assert text.startswith("".join(body["text"] for body in sent))
    if "authorization" in expected.get("request", {}):
        assert requests[0]["headers"].get("authorization") == expected["request"]["authorization"]


@pytest.fixture
def prepared(monkeypatch: pytest.MonkeyPatch, server_url: str, request: pytest.FixtureRequest) -> dict[str, Any]:
    case: dict[str, Any] = request.param
    httpx.delete(f"{server_url}/_requests/{case['name']}")
    monkeypatch.delenv("DETOXIFY_API_KEY", raising=False)
    for name, value in case.get("env", {}).items():
        monkeypatch.setenv(name, value)
    return case


ALL = [pytest.param(case, id=case["name"]) for case in CASES["cases"]]


def test_carries_the_apis_longest_text() -> None:
    assert detoxify_sh.MAX_TEXT_LENGTH == CASES["maxTextLength"]


@pytest.mark.parametrize("prepared", ALL, indirect=True)
def test_sync(prepared: dict[str, Any], server_url: str) -> None:
    delays: list[float] = []
    with detoxify_sh.Detoxify(**options(prepared, server_url, delays), sleep=delays.append) as client:
        call = client.analyze_segments if prepared.get("method") == "analyzeSegments" else client.analyze
        outcome = outcome_of(lambda: call(text_of(prepared)))
    check(prepared, outcome, delays, server_url)


@pytest.mark.parametrize("prepared", ALL, indirect=True)
def test_async(prepared: dict[str, Any], server_url: str) -> None:
    delays: list[float] = []

    async def record(seconds: float) -> None:
        delays.append(seconds)

    async def run() -> dict[str, Any]:
        async with detoxify_sh.AsyncDetoxify(**options(prepared, server_url, delays), sleep=record) as client:
            call = client.analyze_segments if prepared.get("method") == "analyzeSegments" else client.analyze
            try:
                result = await call(text_of(prepared))
            except detoxify_sh.DetoxifyError as error:
                return {"error": error}
            return {"result": shown(result)}

    check(prepared, asyncio.run(run()), delays, server_url)
