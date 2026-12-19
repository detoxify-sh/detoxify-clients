from __future__ import annotations

import asyncio
import json
import re
import threading
import time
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


def by_model(bodies: list[dict[str, str]]) -> httpx.MockTransport:
    """An API where "textdetox" answers its one score and anything else all six."""

    def handle(request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content)
        bodies.append(body)
        if body.get("model") == "textdetox":
            return httpx.Response(200, json={"model": "textdetox", "scores": {"toxicity": 0.9}})
        return ok()

    return httpx.MockTransport(handle)


def test_keeps_each_models_answer_for_a_text_apart_and_no_models_with_the_default_models() -> None:
    bodies: list[dict[str, str]] = []
    client = detoxify_sh.Detoxify(http_client=httpx.Client(transport=by_model(bodies)))
    for _ in range(2):
        assert client.analyze("hi").model == "original"
        assert client.analyze("hi", model="textdetox").scores == detoxify_sh.Scores(toxicity=0.9)
        assert client.analyze("hi", model="original").scores == detoxify_sh.Scores(**SCORES)
    # A text that looks like a model and a text is still only a text.
    client.analyze("9:textdetoxhi")
    assert bodies == [
        {"text": "hi"},
        {"text": "hi", "model": "textdetox"},
        {"text": "9:textdetoxhi"},
    ]


def test_an_answer_of_the_default_model_with_toxicity_alone_is_a_result() -> None:
    mock = httpx.MockTransport(
        lambda request: httpx.Response(200, json={"model": "original", "scores": {"toxicity": 0.4}})
    )
    result = detoxify_sh.Detoxify(http_client=httpx.Client(transport=mock)).analyze("hi")
    assert result == detoxify_sh.AnalyzeResult(model="original", scores=detoxify_sh.Scores(toxicity=0.4))


def test_the_async_client_keeps_models_apart_too() -> None:
    bodies: list[dict[str, str]] = []

    async def run() -> None:
        async with detoxify_sh.AsyncDetoxify(
            http_client=httpx.AsyncClient(transport=by_model(bodies)), model="textdetox"
        ) as client:
            for _ in range(2):
                assert (await client.analyze("hi")).scores == detoxify_sh.Scores(toxicity=0.9)
                assert (await client.analyze("hi", model="original")).scores.insult == 0.1
                assert [each.model for each in await client.analyze_segments("hi", model="another")] == ["original"]

    asyncio.run(run())
    assert bodies == [
        {"text": "hi", "model": "textdetox"},
        {"text": "hi", "model": "original"},
        {"text": "hi", "model": "another"},
    ]


def test_takes_a_model_for_every_call_which_a_call_may_replace_and_refuses_one_that_is_not_a_name() -> None:
    bodies: list[dict[str, str]] = []
    client = detoxify_sh.Detoxify(http_client=httpx.Client(transport=by_model(bodies)), cache=False, model="textdetox")
    assert client.model == "textdetox"
    assert detoxify_sh.Detoxify().model is None
    client.analyze("hi")
    client.analyze("hi", model="another")
    client.analyze_segments("hi", model="original")
    assert [body.get("model") for body in bodies] == ["textdetox", "another", "original"]
    for wrong in ("", 7):
        with pytest.raises(detoxify_sh.DetoxifyError) as raised:
            detoxify_sh.Detoxify(model=wrong)  # type: ignore[arg-type]
        assert raised.value.code == "invalid_configuration"
        with pytest.raises(detoxify_sh.DetoxifyError):
            client.analyze("hi", model=wrong)  # type: ignore[arg-type]
    assert len(bodies) == 3


def test_a_score_the_model_does_not_return_is_none() -> None:
    bodies: list[dict[str, str]] = []
    client = detoxify_sh.Detoxify(http_client=httpx.Client(transport=by_model(bodies)), model="textdetox")
    scores = client.analyze("hi").scores
    assert scores.toxicity == 0.9
    assert (scores.severe_toxicity, scores.obscene, scores.threat, scores.insult, scores.identity_attack) == (
        None,
        None,
        None,
        None,
        None,
    )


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


# Client mode.


def expired() -> httpx.Response:
    return httpx.Response(401, json={"error": {"code": "publishable_key_expired", "message": "Expired."}})


def authorizations(handle: object = None) -> tuple[httpx.MockTransport, list[str | None]]:
    """A transport answering ``ok()`` (or what ``handle`` says for a key), and the keys it was sent."""
    seen: list[str | None] = []

    def respond(request: httpx.Request) -> httpx.Response:
        seen.append(request.headers.get("authorization"))
        return handle(seen[-1]) if callable(handle) else ok()

    return httpx.MockTransport(respond), seen


def configuration(make: object) -> detoxify_sh.DetoxifyError:
    assert callable(make)
    with pytest.raises(detoxify_sh.DetoxifyError) as raised:
        make()
    assert type(raised.value) is detoxify_sh.DetoxifyError
    assert raised.value.code == "invalid_configuration"
    assert raised.value.status is None
    return raised.value


def test_is_server_mode_unless_asked() -> None:
    assert detoxify_sh.Detoxify().mode == "server"
    assert detoxify_sh.Detoxify(mode="client").mode == "client"
    assert detoxify_sh.AsyncDetoxify(mode="client").mode == "client"


def test_a_publishable_key_means_client_mode(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("DETOXIFY_API_KEY", "dtx_from_env")
    mock, seen = authorizations()
    http = httpx.Client(transport=mock)
    by_string = detoxify_sh.Detoxify(publishable_key="dtxp_app", cache=False, http_client=http)
    by_function = detoxify_sh.Detoxify(publishable_key=lambda: "dtxp_fetched", cache=False, http_client=http)
    assert (by_string.mode, by_function.mode) == ("client", "client")
    assert detoxify_sh.AsyncDetoxify(publishable_key="dtxp_app").mode == "client"
    by_string.analyze("hi")
    by_function.analyze("hi")
    assert seen == ["Bearer dtxp_app", "Bearer dtxp_fetched"]
    # So an API key beside it is refused, as anywhere in client mode.
    configuration(lambda: detoxify_sh.Detoxify("dtx_k", publishable_key="dtxp_k"))


def test_refuses_a_mode_it_does_not_know() -> None:
    configuration(lambda: detoxify_sh.Detoxify(mode="browser"))  # type: ignore[arg-type]


def test_client_mode_never_reads_the_environment(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("DETOXIFY_API_KEY", "dtx_from_env")
    mock, seen = authorizations()
    http = httpx.Client(transport=mock)
    detoxify_sh.Detoxify(mode="client", http_client=http).analyze("hi")
    detoxify_sh.Detoxify(mode="client", publishable_key="dtxp_app", http_client=http).analyze("hi")
    assert seen == [None, "Bearer dtxp_app"]


def test_refuses_an_api_key_from_the_environment_that_is_a_publishable_key(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("DETOXIFY_API_KEY", "dtxp_misplaced")
    configuration(lambda: detoxify_sh.Detoxify())


def test_refuses_a_publishable_key_or_a_key_function_in_server_mode() -> None:
    configuration(lambda: detoxify_sh.Detoxify("dtx_k", mode="server", publishable_key="dtxp_k"))
    configuration(lambda: detoxify_sh.Detoxify(None, mode="server", publishable_key=lambda: "dtxp_k"))
    configuration(lambda: detoxify_sh.AsyncDetoxify(None, mode="server", publishable_key="dtxp_k"))


def test_never_puts_a_refused_key_in_the_error() -> None:
    for make in (
        lambda: detoxify_sh.Detoxify("dtx_secret_value", mode="client"),
        lambda: detoxify_sh.Detoxify(mode="client", publishable_key="dtx_secret_value"),
        lambda: detoxify_sh.Detoxify("dtxp_secret_value"),
        lambda: detoxify_sh.AsyncDetoxify("dtx_secret_value", mode="client"),
    ):
        error = configuration(make)
        assert "secret_value" not in str(error) and "secret_value" not in repr(error)


def test_fetches_a_key_once_for_threads_that_call_together_and_keeps_it() -> None:
    fetches: list[int] = []

    def fetch_key() -> str:
        fetches.append(1)
        time.sleep(0.05)
        return f"dtxp_{len(fetches)}"

    mock, seen = authorizations()
    client = detoxify_sh.Detoxify(
        mode="client", publishable_key=fetch_key, cache=False, http_client=httpx.Client(transport=mock)
    )
    threads = [threading.Thread(target=client.analyze, args=(text,)) for text in "abc"]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    client.analyze("d")
    assert len(fetches) == 1
    assert seen == ["Bearer dtxp_1"] * 4


def test_replaces_an_expired_key_once_for_threads_that_find_it_expired_together() -> None:
    fetches: list[int] = []
    # Every thread has been refused the first key before any asks for another.
    refused = threading.Barrier(3)

    def fetch_key() -> str:
        fetches.append(1)
        return f"dtxp_{len(fetches)}"

    def handle(authorization: str | None) -> httpx.Response:
        if authorization == "Bearer dtxp_1":
            refused.wait(timeout=5)
            return expired()
        return ok()

    mock, seen = authorizations(handle)
    client = detoxify_sh.Detoxify(
        mode="client", publishable_key=fetch_key, cache=False, http_client=httpx.Client(transport=mock)
    )
    threads = [threading.Thread(target=client.analyze, args=(text,)) for text in "abc"]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    assert len(fetches) == 2
    assert sorted(filter(None, seen)) == ["Bearer dtxp_1"] * 3 + ["Bearer dtxp_2"] * 3


def test_refuses_an_api_key_its_key_function_returns_without_sending_it() -> None:
    mock, seen = authorizations()
    client = detoxify_sh.Detoxify(
        mode="client", publishable_key=lambda: "dtx_leaked_from_the_server", http_client=httpx.Client(transport=mock)
    )
    error = configuration(lambda: client.analyze("hi"))
    assert "leaked" not in str(error)
    assert seen == []


def test_passes_on_what_its_key_function_raises_and_asks_again_next_time() -> None:
    failure = RuntimeError("your server said no")
    fail = [True]

    def fetch_key() -> str:
        if fail[0]:
            raise failure
        return "dtxp_ok"

    mock, seen = authorizations()
    client = detoxify_sh.Detoxify(mode="client", publishable_key=fetch_key, http_client=httpx.Client(transport=mock))
    with pytest.raises(RuntimeError) as raised:
        client.analyze("hi")
    assert raised.value is failure
    fail[0] = False
    client.analyze("hi")
    assert seen == ["Bearer dtxp_ok"]


def test_raises_an_expired_fixed_key_as_an_authentication_error() -> None:
    mock, seen = authorizations(lambda _: expired())
    client = detoxify_sh.Detoxify(mode="client", publishable_key="dtxp_fixed", http_client=httpx.Client(transport=mock))
    with pytest.raises(detoxify_sh.AuthenticationError) as raised:
        client.analyze("hi")
    assert raised.value.code == "publishable_key_expired"
    assert seen == ["Bearer dtxp_fixed"]


def test_replaces_an_expired_key_for_each_segment_of_a_long_text() -> None:
    fetches: list[int] = []

    def fetch_key() -> str:
        fetches.append(1)
        return f"dtxp_{len(fetches)}"

    # Each key is good for one request, so both segments find theirs expired.
    used: set[str | None] = set()

    def handle(authorization: str | None) -> httpx.Response:
        if authorization in used or authorization == "Bearer dtxp_1":
            used.add(authorization)
            return expired()
        used.add(authorization)
        return ok()

    mock, seen = authorizations(handle)
    client = detoxify_sh.Detoxify(mode="client", publishable_key=fetch_key, http_client=httpx.Client(transport=mock))
    text = "a" * detoxify_sh.MAX_TEXT_LENGTH + " " + "b" * 10
    assert len(client.analyze_segments(text)) == 2
    assert seen == ["Bearer dtxp_1", "Bearer dtxp_2", "Bearer dtxp_2", "Bearer dtxp_3"]


def test_the_async_client_shares_one_fetch_between_calls_in_flight_together() -> None:
    fetches: list[int] = []

    async def fetch_key() -> str:
        fetches.append(1)
        await asyncio.sleep(0.01)
        return f"dtxp_{len(fetches)}"

    mock, seen = authorizations(lambda key: expired() if key == "Bearer dtxp_1" else ok())

    async def run() -> None:
        async with detoxify_sh.AsyncDetoxify(
            mode="client", publishable_key=fetch_key, cache=False, http_client=httpx.AsyncClient(transport=mock)
        ) as client:
            await asyncio.gather(client.analyze("a"), client.analyze("b"), client.analyze("c"))
            await client.analyze("d")

    asyncio.run(run())
    # One fetch before the first requests, and one more when all three were refused together.
    assert len(fetches) == 2
    assert seen == ["Bearer dtxp_1"] * 3 + ["Bearer dtxp_2"] * 4


def test_the_async_client_takes_a_plain_function_too_and_refuses_an_api_key_from_it() -> None:
    mock, seen = authorizations()

    async def run() -> None:
        http = httpx.AsyncClient(transport=mock)
        await detoxify_sh.AsyncDetoxify(mode="client", publishable_key=lambda: "dtxp_plain", http_client=http).analyze(
            "hi"
        )

        async def leaked() -> str:
            return "dtx_leaked_from_the_server"

        client = detoxify_sh.AsyncDetoxify(mode="client", publishable_key=leaked, http_client=http)
        with pytest.raises(detoxify_sh.DetoxifyError) as raised:
            await client.analyze("hi")
        assert raised.value.code == "invalid_configuration"
        assert "leaked" not in str(raised.value)

    asyncio.run(run())
    assert seen == ["Bearer dtxp_plain"]


def test_the_async_client_passes_on_what_its_key_function_raises_and_asks_again() -> None:
    failure = RuntimeError("your server said no")
    fail = [True]

    async def fetch_key() -> str:
        if fail[0]:
            raise failure
        return "dtxp_ok"

    mock, seen = authorizations()

    async def run() -> None:
        client = detoxify_sh.AsyncDetoxify(
            mode="client", publishable_key=fetch_key, http_client=httpx.AsyncClient(transport=mock)
        )
        with pytest.raises(RuntimeError) as raised:
            await client.analyze("hi")
        assert raised.value is failure
        fail[0] = False
        await client.analyze("hi")

    asyncio.run(run())
    assert seen == ["Bearer dtxp_ok"]


# Minting.


def minted() -> httpx.Response:
    return httpx.Response(
        200,
        json={
            "id": "pk_1",
            "publishable_key": "dtxp_minted",
            "expires_at": "2030-01-01T00:10:00.000Z",
            "allowed_origins": ["https://app.example.com"],
            "device_key": None,
            "max_units": 200,
            "label": None,
        },
    )


def test_mints_a_frozen_key_and_never_caches_it() -> None:
    seen: list[httpx.Request] = []
    client = detoxify_sh.Detoxify("dtx_k", http_client=httpx.Client(transport=transport(minted(), seen=seen)))
    key = client.create_publishable_key(expires_in=600, allowed_origins=("https://app.example.com",), max_units=200)
    assert key == detoxify_sh.PublishableKey(
        id="pk_1",
        key="dtxp_minted",
        expires_at="2030-01-01T00:10:00.000Z",
        allowed_origins=("https://app.example.com",),
        device_key=None,
        max_units=200,
        label=None,
    )
    with pytest.raises(AttributeError):
        key.key = "other"  # type: ignore[misc]
    client.create_publishable_key(expires_in=600, allowed_origins=["https://app.example.com"], max_units=200)
    assert [str(request.url) for request in seen] == ["https://api.detoxify.sh/v1/publishable-keys"] * 2
    assert json.loads(seen[0].content) == {
        "expires_in": 600,
        "allowed_origins": ["https://app.example.com"],
        "max_units": 200,
    }


def test_passes_a_device_keys_thumbprint_through_when_minting() -> None:
    seen: list[httpx.Request] = []
    client = detoxify_sh.Detoxify("dtx_k", http_client=httpx.Client(transport=transport(minted(), seen=seen)))
    client.create_publishable_key(device_key="0ZcOCORZNYy-DWpqq30jZyJGHTN0d2HglBV3uiguA4I")
    assert json.loads(seen[0].content) == {"device_key": "0ZcOCORZNYy-DWpqq30jZyJGHTN0d2HglBV3uiguA4I"}


def test_refuses_one_str_where_the_origins_go() -> None:
    seen: list[httpx.Request] = []
    client = detoxify_sh.Detoxify("dtx_k", http_client=httpx.Client(transport=transport(minted(), seen=seen)))
    with pytest.raises(TypeError):
        client.create_publishable_key(allowed_origins="https://app.example.com")
    assert seen == []


def test_cannot_mint_in_client_mode_or_without_an_api_key() -> None:
    seen: list[httpx.Request] = []
    http = httpx.Client(transport=transport(minted(), seen=seen))
    configuration(
        lambda: detoxify_sh.Detoxify(mode="client", publishable_key="dtxp_k", http_client=http).create_publishable_key()
    )
    configuration(lambda: detoxify_sh.Detoxify(None, http_client=http).create_publishable_key())
    assert seen == []


# Asynchronous calls.


def accepted(id: str = "a" * 64) -> httpx.Response:
    return httpx.Response(202, json={"id": id, "status": "pending", "environment": "production"})


def pending() -> httpx.Response:
    return httpx.Response(200, json={"id": "abc", "status": "pending"})


def environments() -> tuple[httpx.MockTransport, list[str]]:
    """Answers a submission with a 202 and anything else with scores; lists what each named."""
    sent: list[str] = []

    def handle(request: httpx.Request) -> httpx.Response:
        environment = json.loads(request.content).get("environment")
        sent.append(environment or "none")
        return accepted() if environment else ok()

    return httpx.MockTransport(handle), sent


def nothing_sent() -> httpx.MockTransport:
    def handle(request: httpx.Request) -> httpx.Response:
        raise AssertionError("nothing should be sent")

    return httpx.MockTransport(handle)


def test_submit_is_never_answered_from_the_cache_and_never_fills_it() -> None:
    mock, sent = environments()
    client = detoxify_sh.Detoxify("dtx_test", http_client=httpx.Client(transport=mock))

    # A result in the cache is not an answer to submit: the call must reach the API.
    client.analyze("hello")
    first = client.submit("hello", environment="production")
    client.submit("hello", environment="production")
    assert sent == ["none", "production", "production"]
    assert first == detoxify_sh.Submission(id="a" * 64, status="pending", environment="production")

    # And a submission is not a result: analyze of a text only submitted still asks.
    client.submit("another", environment="production")
    client.analyze("another")
    assert sent[3:] == ["production", "none"]


def test_submit_neither_reads_nor_writes_a_cache_store() -> None:
    class Store:
        def __init__(self) -> None:
            self.calls: list[str] = []

        def get(self, key: str) -> str | None:
            self.calls.append("get")
            return None

        def set(self, key: str, value: str, ttl_seconds: int) -> None:
            self.calls.append("set")

    mock, sent = environments()
    store = Store()
    client = detoxify_sh.Detoxify("dtx_test", cache=store, http_client=httpx.Client(transport=mock))
    client.submit("hello", environment="production")
    client.submit_large("hello", environment="production")
    assert (sent, store.calls) == (["production", "production"], [])


def test_the_async_client_never_answers_submit_from_the_cache_either() -> None:
    mock, sent = environments()

    async def run() -> None:
        async with detoxify_sh.AsyncDetoxify("dtx_test", http_client=httpx.AsyncClient(transport=mock)) as client:
            await client.analyze("hello")
            await client.submit("hello", environment="production")
            assert await client.submit_large("hello", environment="production") == [
                detoxify_sh.Submission(id="a" * 64, status="pending", environment="production")
            ]
            await client.analyze("hello")

    asyncio.run(run())
    assert sent == ["none", "production", "production"]


def test_sends_a_get_with_no_body_and_no_content_type_for_a_result() -> None:
    seen: list[httpx.Request] = []
    client = detoxify_sh.Detoxify("dtx_test", http_client=httpx.Client(transport=transport(pending(), seen=seen)))

    result = client.get_result("abc")
    assert result == detoxify_sh.AsyncResult(id="abc", status="pending")
    assert result.result is None and result.error is None
    assert seen[0].method == "GET"
    assert str(seen[0].url) == "https://api.detoxify.sh/v1/results/abc"
    assert seen[0].content == b""
    assert "content-type" not in seen[0].headers and "content-length" not in seen[0].headers
    assert seen[0].headers["authorization"] == "Bearer dtx_test"

    async def run() -> None:
        http = httpx.AsyncClient(transport=transport(pending(), seen=seen))
        async with detoxify_sh.AsyncDetoxify("dtx_test", http_client=http) as later:
            assert await later.get_result("a/b") == result

    asyncio.run(run())
    assert seen[1].method == "GET" and seen[1].content == b"" and "content-type" not in seen[1].headers
    assert seen[1].url.raw_path == b"/v1/results/a%2Fb"


def test_a_result_is_typed_and_frozen() -> None:
    answers = transport(
        httpx.Response(200, json={"id": "abc", "status": "completed", "result": {"model": "original", "scores": SCORES}}),
        httpx.Response(200, json={"id": "abc", "status": "failed", "error": {"code": "analysis_failed", "message": "No."}}),
    )
    client = detoxify_sh.Detoxify("dtx_test", http_client=httpx.Client(transport=answers))

    completed = client.get_result("abc")
    assert completed.status == "completed" and completed.error is None
    assert completed.result == detoxify_sh.AnalyzeResult(model="original", scores=detoxify_sh.Scores(**SCORES))
    failed = client.get_result("abc")
    assert failed.status == "failed" and failed.result is None
    assert failed.error == detoxify_sh.ResultError(code="analysis_failed", message="No.")
    with pytest.raises(AttributeError):
        failed.status = "completed"  # type: ignore[misc]


def test_refuses_a_call_that_names_no_environment_or_a_text_or_an_id_that_is_not_a_str_before_sending() -> None:
    client = detoxify_sh.Detoxify("dtx_test", http_client=httpx.Client(transport=nothing_sent()))

    for attempt in (
        lambda: client.submit("hello"),  # type: ignore[call-arg]
        lambda: client.submit("hello", "production"),  # type: ignore[misc]
        lambda: client.submit("hello", environment=""),
        lambda: client.submit("hello", environment=None),  # type: ignore[arg-type]
        lambda: client.submit(5, environment="production"),  # type: ignore[arg-type]
        lambda: client.submit_large("hello"),  # type: ignore[call-arg]
        lambda: client.submit_large("hello", environment=7),  # type: ignore[arg-type]
        lambda: client.get_result(""),
        lambda: client.get_result(None),  # type: ignore[arg-type]
        lambda: client.wait_for_result(5),  # type: ignore[arg-type]
    ):
        with pytest.raises(TypeError):
            attempt()

    async def run() -> None:
        later = detoxify_sh.AsyncDetoxify("dtx_test", http_client=httpx.AsyncClient(transport=nothing_sent()))
        for make in (
            lambda: later.submit("hello", environment=""),
            lambda: later.submit_large(5, environment="production"),  # type: ignore[arg-type]
            lambda: later.get_result(""),
            lambda: later.wait_for_result(""),
        ):
            with pytest.raises(TypeError):
                await make()

    asyncio.run(run())


def test_the_environment_is_never_read_from_the_process(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("DETOXIFY_ENVIRONMENT", "production")
    client = detoxify_sh.Detoxify("dtx_test", http_client=httpx.Client(transport=nothing_sent()))
    with pytest.raises(TypeError):
        client.submit("hello")  # type: ignore[call-arg]


def test_client_mode_has_no_asynchronous_calls() -> None:
    client = detoxify_sh.Detoxify(publishable_key="dtxp_test", http_client=httpx.Client(transport=nothing_sent()))
    for attempt in (
        lambda: client.submit("hello", environment="production"),
        lambda: client.submit_large("hello", environment="production"),
        lambda: client.get_result("abc"),
        lambda: client.wait_for_result("abc"),
    ):
        assert configuration(attempt).code == "invalid_configuration"


def test_says_how_long_it_waited_when_it_gives_up() -> None:
    delays: list[float] = []
    seen: list[httpx.Request] = []
    client = detoxify_sh.Detoxify(
        "dtx_test", http_client=httpx.Client(transport=transport(pending(), seen=seen)), sleep=delays.append
    )

    with pytest.raises(detoxify_sh.DetoxifyError) as raised:
        client.wait_for_result("abc", timeout=1)
    assert type(raised.value) is detoxify_sh.DetoxifyError
    assert (raised.value.code, raised.value.status) == ("wait_timeout", None)
    assert "0.5 seconds" in str(raised.value)
    assert (delays, len(seen)) == ([0.5], 2)

    # A wait that lands exactly on the limit is still made; no time at all is one ask.
    del delays[:], seen[:]
    with pytest.raises(detoxify_sh.DetoxifyError, match="1.5 seconds"):
        client.wait_for_result("abc", timeout=1.5)
    assert (delays, len(seen)) == ([0.5, 1.0], 3)
    del delays[:], seen[:]
    with pytest.raises(detoxify_sh.DetoxifyError, match="after 0 seconds"):
        client.wait_for_result("abc", timeout=0)
    assert (delays, len(seen)) == ([], 1)


def test_waits_a_minute_unless_told() -> None:
    delays: list[float] = []
    client = detoxify_sh.Detoxify(
        "dtx_test", http_client=httpx.Client(transport=transport(pending())), sleep=delays.append
    )
    with pytest.raises(detoxify_sh.DetoxifyError, match="57.5 seconds"):
        client.wait_for_result("abc")
    assert detoxify_sh.DEFAULT_WAIT_TIMEOUT == 60
    assert delays == [0.5, 1, 2, 4] + [5] * 10


def test_the_async_wait_stops_when_its_task_is_cancelled() -> None:
    seen: list[httpx.Request] = []

    async def run() -> None:
        waiting = asyncio.Event()

        async def sleep(seconds: float) -> None:
            waiting.set()
            await asyncio.Event().wait()

        http = httpx.AsyncClient(transport=transport(pending(), seen=seen))
        async with detoxify_sh.AsyncDetoxify("dtx_test", http_client=http, sleep=sleep) as client:
            task = asyncio.ensure_future(client.wait_for_result("abc"))
            await waiting.wait()
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task

    asyncio.run(run())
    assert len(seen) == 1


def test_plan_required_is_a_permission_error() -> None:
    refused = httpx.Response(
        403, json={"error": {"code": "plan_required", "message": "No.", "help_url": "https://console.example.test/plan/"}}
    )
    client = detoxify_sh.Detoxify("dtx_test", http_client=httpx.Client(transport=transport(refused)))
    with pytest.raises(detoxify_sh.PermissionDeniedError) as raised:
        client.submit("hello", environment="production")
    assert raised.value.help_url == "https://console.example.test/plan/"
