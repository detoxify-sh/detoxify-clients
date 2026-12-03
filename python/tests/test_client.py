from __future__ import annotations

import asyncio
import json
import re
from email.utils import format_datetime
from datetime import datetime, timedelta, timezone
from pathlib import Path

import httpx
import pytest

import detoxify_sh

ROOT = Path(__file__).resolve().parents[1]
SCORES = {
    field: 0.1
    for field in ("toxicity", "severe_toxicity", "obscene", "threat", "insult", "identity_attack")
}


def transport(*responses: httpx.Response, seen: list[httpx.Request] | None = None) -> httpx.MockTransport:
    queue = list(responses)

    def handle(request: httpx.Request) -> httpx.Response:
        if seen is not None:
            seen.append(request)
        return queue.pop(0) if len(queue) > 1 else queue[0]

    return httpx.MockTransport(handle)


def ok() -> httpx.Response:
    return httpx.Response(200, json={"model": "original", "scores": SCORES})


def test_calls_production_by_default_and_trims_a_trailing_slash() -> None:
    seen: list[httpx.Request] = []
    http = httpx.Client(transport=transport(ok(), seen=seen))
    detoxify_sh.Detoxify(http_client=http).analyze("hi")
    detoxify_sh.Detoxify(http_client=http, base_url="https://api.example.test/").analyze("hi")
    assert [str(request.url) for request in seen] == [
        "https://api.detoxify.sh/v1/analyze",
        "https://api.example.test/v1/analyze",
    ]


def test_none_sends_no_key_even_with_one_in_the_environment(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("DETOXIFY_API_KEY", "dtx_from_env")
    seen: list[httpx.Request] = []
    http = httpx.Client(transport=transport(ok(), seen=seen))
    detoxify_sh.Detoxify(None, http_client=http).analyze("hi")
    detoxify_sh.Detoxify(http_client=http).analyze("hi")
    assert "authorization" not in seen[0].headers
    assert seen[1].headers["authorization"] == "Bearer dtx_from_env"


def test_refuses_something_other_than_a_str_before_calling() -> None:
    seen: list[httpx.Request] = []
    client = detoxify_sh.Detoxify(http_client=httpx.Client(transport=transport(ok(), seen=seen)))
    with pytest.raises(TypeError):
        client.analyze(42)  # type: ignore[arg-type]
    assert seen == []


def test_keeps_the_network_failure_as_the_cause() -> None:
    failure = httpx.ConnectError("refused")

    def handle(request: httpx.Request) -> httpx.Response:
        raise failure

    client = detoxify_sh.Detoxify(max_retries=0, http_client=httpx.Client(transport=httpx.MockTransport(handle)))
    with pytest.raises(detoxify_sh.NetworkError) as raised:
        client.analyze("hi")
    assert raised.value.__cause__ is failure
    assert raised.value.code is None


def test_reads_retry_after_as_an_http_date_too() -> None:
    later = format_datetime(datetime.now(timezone.utc) + timedelta(seconds=5), usegmt=True)
    delays: list[float] = []
    client = detoxify_sh.Detoxify(
        sleep=delays.append,
        http_client=httpx.Client(
            transport=transport(
                httpx.Response(429, headers={"retry-after": later}, json={"error": {"code": "rate_limited", "message": "Slow."}}),
                ok(),
            )
        ),
    )
    client.analyze("hi")
    assert 4 <= delays[0] <= 6


def test_the_version_is_the_manifests() -> None:
    # Read by pattern: tomllib is not in Python 3.10.
    manifest = re.search(r'^version = "([^"]+)"$', (ROOT / "pyproject.toml").read_text("utf-8"), re.M)
    assert manifest and detoxify_sh.__version__ == manifest.group(1)


def test_the_result_is_typed_and_frozen() -> None:
    result = detoxify_sh.Detoxify(http_client=httpx.Client(transport=transport(ok()))).analyze("hi")
    assert result.scores.identity_attack == 0.1
    with pytest.raises(AttributeError):
        result.model = "other"  # type: ignore[misc]
    assert json.dumps(result.scores.__dict__)


def recording(*responses: httpx.Response) -> tuple[httpx.MockTransport, list[str]]:
    texts: list[str] = []
    queue = list(responses)

    def handle(request: httpx.Request) -> httpx.Response:
        texts.append(json.loads(request.content)["text"])
        return queue.pop(0) if len(queue) > 1 else queue[0]

    return httpx.MockTransport(handle), texts


def invalid() -> httpx.Response:
    return httpx.Response(400, json={"error": {"code": "invalid_request", "message": "No."}})


def test_answers_the_same_text_again_from_memory_by_default() -> None:
    mock, texts = recording(ok())
    client = detoxify_sh.Detoxify(http_client=httpx.Client(transport=mock))
    first = client.analyze("hi")
    assert client.analyze("hi") == first
    assert texts == ["hi"]


def test_calls_the_api_for_a_different_text() -> None:
    mock, texts = recording(ok())
    client = detoxify_sh.Detoxify(http_client=httpx.Client(transport=mock))
    for text in ("hi", "hi ", "Hi"):
        client.analyze(text)
    assert texts == ["hi", "hi ", "Hi"]


def test_does_not_keep_an_error() -> None:
    mock, texts = recording(invalid(), ok())
    client = detoxify_sh.Detoxify(http_client=httpx.Client(transport=mock))
    with pytest.raises(detoxify_sh.InvalidRequestError):
        client.analyze("hi")
    client.analyze("hi")
    client.analyze("hi")
    assert texts == ["hi", "hi"]


@pytest.mark.parametrize("cache", [False, None, detoxify_sh.CacheOptions(max_size=0)])
def test_the_cache_is_off_with_false_none_or_max_size_0(cache: detoxify_sh.CacheOptions | bool | None) -> None:
    mock, texts = recording(ok())
    client = detoxify_sh.Detoxify(http_client=httpx.Client(transport=mock), cache=cache)
    client.analyze("hi")
    client.analyze("hi")
    assert texts == ["hi", "hi"]


def test_the_cache_follows_the_size_and_age_it_is_given() -> None:
    now = [0.0]
    mock, texts = recording(ok())
    client = detoxify_sh.Detoxify(
        http_client=httpx.Client(transport=mock),
        cache=detoxify_sh.CacheOptions(max_size=1, max_age=1.0, clock=lambda: now[0]),
    )
    client.analyze("a")
    client.analyze("b")
    client.analyze("a")
    now[0] = 0.999
    client.analyze("a")
    now[0] = 1.0
    client.analyze("a")
    assert texts == ["a", "b", "a", "a"]


def test_refuses_cache_settings_that_make_no_sense() -> None:
    with pytest.raises(ValueError):
        detoxify_sh.Detoxify(cache=detoxify_sh.CacheOptions(max_size=-1))


def test_the_async_client_caches_too() -> None:
    texts: list[str] = []

    def handle(request: httpx.Request) -> httpx.Response:
        texts.append(json.loads(request.content)["text"])
        return invalid() if len(texts) == 1 else ok()

    async def run() -> None:
        async with detoxify_sh.AsyncDetoxify(
            http_client=httpx.AsyncClient(transport=httpx.MockTransport(handle))
        ) as client:
            with pytest.raises(detoxify_sh.InvalidRequestError):
                await client.analyze("hi")
            first = await client.analyze("hi")
            assert await client.analyze("hi") == first
            await client.analyze("other")

    asyncio.run(run())
    assert texts == ["hi", "hi", "other"]


def test_the_async_client_can_turn_the_cache_off() -> None:
    mock, texts = recording(ok())

    async def run() -> None:
        async with detoxify_sh.AsyncDetoxify(http_client=httpx.AsyncClient(transport=mock), cache=False) as client:
            await client.analyze("hi")
            await client.analyze("hi")

    asyncio.run(run())
    assert texts == ["hi", "hi"]
