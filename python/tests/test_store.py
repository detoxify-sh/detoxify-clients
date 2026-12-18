from __future__ import annotations

import asyncio
import contextlib
import json
import os
import secrets
import sqlite3
import time
from typing import Any, Callable, Iterator
from urllib.parse import unquote, urlsplit

import httpx
import pytest

import detoxify_sh
from detoxify_sh.cache import AsyncRedisStore, RedisStore, SQLStore, sql_statements

from conftest import CONFORMANCE

CACHE: dict[str, Any] = json.loads((CONFORMANCE / "cache.json").read_text("utf-8"))
BASE = "https://api.example.test"
SCORES = {
    "toxicity": 0.9,
    "severe_toxicity": 0.1,
    "obscene": 0.8,
    "threat": 0.01,
    "insult": 0.7,
    "identity_attack": 0.02,
}
# The API's order for a value's scores: the six of "original", then the one only another model has.
ORDER = (*SCORES, "sexual_explicit")
VALUE: str = CACHE["values"][0]["value"]


def api(*, fail_first: bool = False) -> tuple[httpx.MockTransport, list[str]]:
    """An API that scores everything the same, and the texts it was sent."""
    texts: list[str] = []

    def handle(request: httpx.Request) -> httpx.Response:
        texts.append(json.loads(request.content)["text"])
        if fail_first and len(texts) == 1:
            return httpx.Response(400, json={"error": {"code": "invalid_request", "message": "No."}})
        return httpx.Response(200, json={"model": "original", "scores": SCORES})

    return httpx.MockTransport(handle), texts


def client(mock: httpx.MockTransport, **options: Any) -> detoxify_sh.Detoxify:
    return detoxify_sh.Detoxify(None, base_url=BASE, http_client=httpx.Client(transport=mock), **options)


def async_client(mock: httpx.MockTransport, **options: Any) -> detoxify_sh.AsyncDetoxify:
    return detoxify_sh.AsyncDetoxify(
        None, base_url=BASE, http_client=httpx.AsyncClient(transport=mock), **options
    )


class MemoryStore:
    def __init__(self) -> None:
        self.entries: dict[str, str] = {}
        self.sets: list[tuple[str, str, int]] = []

    def get(self, key: str) -> str | None:
        return self.entries.get(key)

    def set(self, key: str, value: str, ttl_seconds: int) -> None:
        self.entries[key] = value
        self.sets.append((key, value, ttl_seconds))


class AsyncMemoryStore(MemoryStore):
    async def get(self, key: str) -> str | None:  # type: ignore[override]
        return self.entries.get(key)

    async def set(self, key: str, value: str, ttl_seconds: int) -> None:  # type: ignore[override]
        super().set(key, value, ttl_seconds)


# The shared vectors.


@pytest.mark.parametrize("case", CACHE["keys"])
def test_makes_the_keys_every_client_makes(case: dict[str, str]) -> None:
    assert detoxify_sh.cache_key(case["baseUrl"], case["text"]) == case["key"]
    assert detoxify_sh.cache_key(case["baseUrl"] + "//", case["text"]) == case["key"]
    # And that is the key the client asks its store for.
    mock, _ = api()
    store = MemoryStore()
    detoxify_sh.Detoxify(
        None, base_url=case["baseUrl"], http_client=httpx.Client(transport=mock), cache=store
    ).analyze(case["text"])
    assert list(store.entries) == [case["key"]]


@pytest.mark.parametrize("case", CACHE["modelKeys"])
def test_makes_the_keys_of_a_request_that_names_a_model(case: dict[str, str]) -> None:
    assert detoxify_sh.cache_key(case["baseUrl"], case["text"], case["model"]) == case["key"]
    assert detoxify_sh.cache_key(case["baseUrl"] + "//", case["text"], case["model"]) == case["key"]
    # And that is the key the client asks its store for, the model named by the client or the call.
    mock, _ = api()
    for named in ({"model": case["model"]}, {}):
        store = MemoryStore()
        detoxify_sh.Detoxify(
            None, base_url=case["baseUrl"], http_client=httpx.Client(transport=mock), cache=store, **named
        ).analyze(case["text"], **({} if named else {"model": case["model"]}))
        assert list(store.entries) == [case["key"]]


def test_the_constants_are_the_shared_ones() -> None:
    assert detoxify_sh.CACHE_KEY_PREFIX == CACHE["keyPrefix"]
    assert detoxify_sh.MODEL_CACHE_KEY_PREFIX == CACHE["modelKeyPrefix"]
    assert detoxify_sh.DEFAULT_CACHE_TTL_SECONDS == CACHE["ttlSeconds"]
    assert detoxify_sh.DEFAULT_CACHE_TIMEOUT * 1000 == CACHE["timeoutMs"]


@pytest.mark.parametrize("case", CACHE["values"])
def test_reads_the_values_every_client_writes(case: dict[str, Any]) -> None:
    mock, texts = api()
    store = MemoryStore()
    store.entries[detoxify_sh.cache_key(BASE, "hi")] = case["value"]
    result = client(mock, cache=store).analyze("hi")
    assert texts == []
    assert result == detoxify_sh.AnalyzeResult(
        model=case["result"]["model"], scores=detoxify_sh.Scores(**case["result"]["scores"])
    )


@pytest.mark.parametrize("case", CACHE["values"])
def test_writes_each_value_as_it_reads_it(case: dict[str, Any]) -> None:
    # The API answers what the example holds; what the store is given reads as the same result.
    mock = httpx.MockTransport(lambda request: httpx.Response(200, content=case["value"]))
    store = MemoryStore()
    client(mock, cache=store).analyze("hi")
    [(_, written, _)] = store.sets
    assert json.loads(written) == case["result"]
    # Compactly, model first, and the scores the result has in the API's order.
    assert " " not in written and "\n" not in written
    assert list(json.loads(written)) == ["model", "scores"]
    assert list(json.loads(written)["scores"]) == [name for name in ORDER if name in case["result"]["scores"]]


def test_writes_a_result_of_one_score_as_one_score() -> None:
    mock = httpx.MockTransport(
        lambda request: httpx.Response(200, json={"model": "textdetox", "scores": {"toxicity": 0.9, "new": 1}})
    )
    store = MemoryStore()
    client(mock, cache=store).analyze("hi", model="textdetox")
    assert store.sets == [
        (
            detoxify_sh.cache_key(BASE, "hi", "textdetox"),
            '{"model":"textdetox","scores":{"toxicity":0.9}}',
            CACHE["ttlSeconds"],
        )
    ]


def test_a_named_models_results_have_keys_of_their_own_and_no_models_stay_where_they_were() -> None:
    bodies: list[dict[str, str]] = []

    def handle(request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content)
        bodies.append(body)
        if body.get("model") == "textdetox":
            return httpx.Response(200, json={"model": "textdetox", "scores": {"toxicity": 0.9}})
        return httpx.Response(200, json={"model": "original", "scores": SCORES})

    store = MemoryStore()
    detoxify = client(httpx.MockTransport(handle), cache=store)
    one_score = detoxify_sh.AnalyzeResult(model="textdetox", scores=detoxify_sh.Scores(toxicity=0.9))
    # Each twice: the second is answered by the store, one entry each.
    for _ in range(2):
        assert detoxify.analyze("hello").model == "original"
        assert detoxify.analyze("hello", model="textdetox") == one_score
    assert bodies == [{"text": "hello"}, {"text": "hello", "model": "textdetox"}]
    assert store.entries == {
        detoxify_sh.cache_key(BASE, "hello"): VALUE,
        detoxify_sh.cache_key(BASE, "hello", "textdetox"): '{"model":"textdetox","scores":{"toxicity":0.9}}',
    }
    assert [key[:12] for key in store.entries] == [CACHE["keyPrefix"], CACHE["modelKeyPrefix"]]


@pytest.mark.parametrize("value", CACHE["invalidValues"])
def test_a_value_that_is_not_a_result_is_a_miss_and_is_replaced(value: str) -> None:
    mock, texts = api()
    store = MemoryStore()
    key = detoxify_sh.cache_key(BASE, "hi")
    store.entries[key] = value
    client(mock, cache=store).analyze("hi")
    assert texts == ["hi"]
    assert store.entries[key] == VALUE


# The client and a store.


def test_writes_the_api_s_json_for_six_hours_and_never_the_text() -> None:
    mock, texts = api()
    store = MemoryStore()
    text = "a secret thing somebody wrote"
    result = client(mock, cache=store).analyze(text)
    assert store.sets == [(detoxify_sh.cache_key(BASE, text), VALUE, CACHE["ttlSeconds"])]
    assert json.loads(VALUE) == {"model": result.model, "scores": SCORES}
    assert text not in repr(store.sets)
    assert "secret" not in repr(store.sets)


def test_two_clients_share_a_hit_and_keep_nothing_in_memory() -> None:
    mock, texts = api()
    store = MemoryStore()
    first, second = client(mock, cache=store), client(mock, cache=store)
    result = first.analyze("hi")
    assert second.analyze("hi") == result
    assert texts == ["hi"]
    # Not in memory either: with the store emptied, the first client asks the API again.
    store.entries.clear()
    first.analyze("hi")
    assert texts == ["hi", "hi"]
    # Another address is another key.
    detoxify_sh.Detoxify(
        None, base_url="https://other.example.test", http_client=httpx.Client(transport=mock), cache=store
    ).analyze("hi")
    assert texts == ["hi", "hi", "hi"]


def test_an_error_is_not_kept() -> None:
    mock, texts = api(fail_first=True)
    store = MemoryStore()
    detoxify = client(mock, cache=store)
    with pytest.raises(detoxify_sh.InvalidRequestError):
        detoxify.analyze("hi")
    assert store.sets == []
    detoxify.analyze("hi")
    assert texts == ["hi", "hi"]
    assert len(store.sets) == 1


def test_each_segment_of_a_long_text_has_a_key_of_its_own() -> None:
    mock, texts = api()
    store = MemoryStore()
    client(mock, cache=store).analyze("One. " * 3000)
    assert len(texts) > 1
    assert [key for key, _, _ in store.sets] == [detoxify_sh.cache_key(BASE, text) for text in texts]


def test_client_mode_takes_a_store_and_a_publishable_key_is_never_kept() -> None:
    def handle(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/v1/publishable-keys":
            return httpx.Response(
                200, json={"id": "pk_1", "publishable_key": "dtxp_minted", "expires_at": "2030-01-01T00:00:00Z"}
            )
        return httpx.Response(200, json={"model": "original", "scores": SCORES})

    http = httpx.Client(transport=httpx.MockTransport(handle))
    store = MemoryStore()
    server = detoxify_sh.Detoxify("dtx_secret", base_url=BASE, http_client=http, cache=store)
    server.create_publishable_key()
    assert store.sets == []
    app = detoxify_sh.Detoxify(publishable_key="dtxp_minted", base_url=BASE, http_client=http, cache=store)
    assert app.mode == "client"
    app.analyze("hi")
    assert len(store.sets) == 1
    assert "dtx" not in repr(store.sets)


class Broken:
    def get(self, key: str) -> str | None:
        raise ConnectionError("get is down")

    def set(self, key: str, value: str, ttl_seconds: int) -> None:
        raise ConnectionError("set is down")


def test_a_store_that_raises_never_fails_a_call_and_the_hook_hears() -> None:
    mock, texts = api()
    heard: list[tuple[str, str]] = []
    detoxify = client(mock, cache=Broken(), on_cache_error=lambda error, op: heard.append((op, str(error))))
    assert detoxify.analyze("hi").scores.toxicity == 0.9
    assert detoxify.analyze("hi").scores.toxicity == 0.9
    assert texts == ["hi", "hi"]
    assert heard == [("get", "get is down"), ("set", "set is down")] * 2
    # And with no hook, nothing is said at all.
    assert client(mock, cache=Broken()).analyze("hi").scores.toxicity == 0.9


def test_a_hook_that_raises_does_not_fail_the_call() -> None:
    mock, _ = api()

    def hook(error: Exception, operation: str) -> None:
        raise RuntimeError("the hook is broken too")

    assert client(mock, cache=Broken(), on_cache_error=hook).analyze("hi").scores.toxicity == 0.9

    async def run() -> None:
        async with async_client(mock, cache=Broken(), on_cache_error=hook) as detoxify:
            assert (await detoxify.analyze("hi")).scores.toxicity == 0.9

    asyncio.run(run())


def test_the_sync_client_reports_a_slow_store_and_still_uses_its_answer() -> None:
    # It cannot abandon a call it is waiting for: the driver's own timeout does that.
    class Slow(MemoryStore):
        def get(self, key: str) -> str | None:
            time.sleep(0.03)
            return super().get(key)

    mock, texts = api()
    heard: list[tuple[str, type]] = []
    store = Slow()
    detoxify = client(
        mock, cache=store, cache_timeout=0.01, on_cache_error=lambda error, op: heard.append((op, type(error)))
    )
    detoxify.analyze("hi")
    detoxify.analyze("hi")
    assert texts == ["hi"]
    assert heard == [("get", TimeoutError), ("get", TimeoutError)]


def test_the_sync_client_refuses_an_async_store_and_a_limit_of_nothing() -> None:
    with pytest.raises(TypeError):
        detoxify_sh.Detoxify(cache=AsyncMemoryStore())
    with pytest.raises(ValueError):
        detoxify_sh.Detoxify(cache_timeout=0)


def test_cache_options_and_false_still_mean_memory_and_nothing() -> None:
    mock, texts = api()
    detoxify = client(mock, cache=detoxify_sh.CacheOptions(max_size=5))
    detoxify.analyze("hi")
    detoxify.analyze("hi")
    assert texts == ["hi"]
    off = client(mock, cache=False)
    off.analyze("hi")
    off.analyze("hi")
    assert texts == ["hi", "hi", "hi"]


# The async client.


def test_the_async_client_keeps_results_in_an_async_store() -> None:
    mock, texts = api(fail_first=True)
    store = AsyncMemoryStore()

    async def run() -> None:
        async with async_client(mock, cache=store) as first, async_client(mock, cache=store) as second:
            with pytest.raises(detoxify_sh.InvalidRequestError):
                await first.analyze("hi")
            assert store.sets == []
            result = await first.analyze("hi")
            assert await second.analyze("hi") == result

    asyncio.run(run())
    assert texts == ["hi", "hi"]
    assert store.sets == [(detoxify_sh.cache_key(BASE, "hi"), VALUE, CACHE["ttlSeconds"])]


def test_the_async_client_takes_a_store_with_plain_methods() -> None:
    mock, texts = api()
    store = MemoryStore()

    async def run() -> None:
        async with async_client(mock, cache=store) as detoxify:
            await detoxify.analyze("hi")
            await detoxify.analyze("hi")

    asyncio.run(run())
    assert texts == ["hi"]


def test_the_async_client_abandons_a_store_that_hangs() -> None:
    class Hangs:
        async def get(self, key: str) -> str | None:
            await asyncio.sleep(30)
            return None

        async def set(self, key: str, value: str, ttl_seconds: int) -> None:
            await asyncio.sleep(30)

    mock, texts = api()
    heard: list[tuple[str, type, str]] = []

    async def run() -> None:
        async with async_client(
            mock,
            cache=Hangs(),
            cache_timeout=0.02,
            on_cache_error=lambda error, op: heard.append((op, type(error), str(error))),
        ) as detoxify:
            assert (await detoxify.analyze("hi")).scores.toxicity == 0.9

    started = time.monotonic()
    asyncio.run(run())
    assert time.monotonic() - started < 2
    assert texts == ["hi"]
    assert heard == [
        ("get", TimeoutError, "The cache store's get took too long."),
        ("set", TimeoutError, "The cache store's set took too long."),
    ]


def test_the_async_client_survives_a_store_that_raises() -> None:
    class AsyncBroken:
        async def get(self, key: str) -> str | None:
            raise ConnectionError("down")

        def set(self, key: str, value: str, ttl_seconds: int) -> None:
            raise ConnectionError("down")  # before anything can be awaited

    mock, texts = api()
    heard: list[str] = []

    async def run() -> None:
        async with async_client(mock, cache=AsyncBroken(), on_cache_error=lambda _, op: heard.append(op)) as detoxify:
            await detoxify.analyze("hi")

    asyncio.run(run())
    assert texts == ["hi"]
    assert heard == ["get", "set"]


# The Redis stores, against fakes with redis-py's shape.


class FakeRedis:
    """redis.Redis as it is by default: values come back as bytes."""

    def __init__(self, decode: bool = False) -> None:
        self.decode = decode
        self.entries: dict[str, str] = {}
        self.expiries: dict[str, int] = {}

    def get(self, name: str) -> bytes | str | None:
        value = self.entries.get(name)
        return value if value is None or self.decode else value.encode("utf-8")

    def set(self, name: str, value: str, ex: int | None = None) -> bool:
        assert ex is not None
        self.entries[name] = value
        self.expiries[name] = ex
        return True


class FakeAsyncRedis(FakeRedis):
    async def get(self, name: str) -> bytes | str | None:  # type: ignore[override]
        return super().get(name)

    async def set(self, name: str, value: str, ex: int | None = None) -> bool:  # type: ignore[override]
        return super().set(name, value, ex)


@pytest.mark.parametrize("decode", [False, True])
def test_the_redis_store_gets_and_sets_with_an_expiry(decode: bool) -> None:
    redis = FakeRedis(decode)
    store = RedisStore(redis)
    assert store.get("k") is None
    store.set("k", "v é", 60)
    assert store.get("k") == "v é"
    assert redis.expiries == {"k": 60}
    RedisStore(redis, ttl_seconds=5).set("k", "v", 60)
    assert redis.expiries == {"k": 5}

    mock, texts = api()
    client(mock, cache=store).analyze("hi")
    client(mock, cache=store).analyze("hi")
    assert texts == ["hi"]
    assert redis.expiries[detoxify_sh.cache_key(BASE, "hi")] == CACHE["ttlSeconds"]


def test_the_async_redis_store_gets_and_sets_with_an_expiry() -> None:
    redis = FakeAsyncRedis()
    mock, texts = api()

    async def run() -> None:
        store = AsyncRedisStore(redis, ttl_seconds=90)
        assert await store.get("k") is None
        async with async_client(mock, cache=store) as detoxify:
            await detoxify.analyze("hi")
            await detoxify.analyze("hi")

    asyncio.run(run())
    assert texts == ["hi"]
    assert redis.expiries == {detoxify_sh.cache_key(BASE, "hi"): 90}


def test_the_redis_stores_refuse_what_is_not_a_client_or_a_lifetime() -> None:
    for make in (RedisStore, AsyncRedisStore):
        with pytest.raises(TypeError):
            make(object())
        for ttl in (0, -1, 1.5, True):
            with pytest.raises(ValueError):
                make(FakeRedis(), ttl_seconds=ttl)


# The SQL store.

SQL = CACHE["sql"]


@pytest.mark.parametrize("dialect", SQL["dialects"])
def test_the_statements_are_the_shared_ones(dialect: Any) -> None:
    def shared(sql: str, table: str, mark: Callable[[int], str]) -> str:
        parts = sql.replace("{table}", table).split("?")
        return "".join(part + mark(index) for index, part in enumerate(parts[:-1], 1)) + parts[-1]

    marks: dict[str, Callable[[int], str]] = {
        "qmark": lambda _: "?",
        "format": lambda _: "%s",
        "pyformat": lambda _: "%s",
        "numeric": lambda index: f":{index}",
    }
    for style, mark in marks.items():
        for table in (SQL["table"], "My_table2"):
            statements = sql_statements(dialect, table=table, paramstyle=style)  # type: ignore[arg-type]
            assert statements.create_table == shared(SQL["createTable"], table, mark)
            assert statements.get == shared(SQL["get"], table, mark)
            assert statements.set == shared(SQL["set"][dialect], table, mark)
            assert statements.purge == shared(SQL["purge"], table, mark)
    # Left to itself: ? for sqlite3, %s for the drivers of the others; and the shared table.
    default = sql_statements(dialect)
    assert default == sql_statements(
        dialect, table=SQL["table"], paramstyle="qmark" if dialect == "sqlite" else "format"
    )
    assert SQLStore(sqlite3.connect(":memory:"), dialect=dialect).statements == default


@pytest.mark.parametrize(
    "table", ["", "1table", "my-table", "a b", "a;drop table x", 'a"b', "a.b", "tablé", "a\n", None]
)
def test_refuses_a_table_name_that_is_not_a_plain_name(table: Any) -> None:
    with pytest.raises(ValueError):
        sql_statements("postgres", table=table)
    with pytest.raises(ValueError):
        SQLStore(sqlite3.connect(":memory:"), dialect="sqlite", table=table)


def test_refuses_an_unknown_dialect_paramstyle_connection_or_lifetime() -> None:
    connection = sqlite3.connect(":memory:")
    with pytest.raises(ValueError):
        SQLStore(connection, dialect="oracle")  # type: ignore[arg-type]
    with pytest.raises(ValueError):
        SQLStore(connection, dialect="sqlite", paramstyle="named")  # type: ignore[arg-type]
    with pytest.raises(ValueError):
        SQLStore(connection, dialect="sqlite", ttl_seconds=0)
    with pytest.raises(TypeError):
        SQLStore("postgres://db.example.test/x", dialect="postgres")


class FakeCursor:
    def __init__(self, connection: FakeConnection) -> None:
        self.connection = connection

    def execute(self, sql: str, values: tuple[object, ...]) -> None:
        self.connection.log.append(("execute", sql, values))
        if self.connection.fails:
            raise RuntimeError("the statement failed")

    def fetchone(self) -> object:
        return self.connection.row

    def close(self) -> None:
        self.connection.log.append(("close",))


class FakeConnection:
    """A DB-API connection that records what it is asked."""

    def __init__(self, row: object = None, fails: bool = False, **attributes: object) -> None:
        self.row = row
        self.fails = fails
        self.log: list[tuple[Any, ...]] = []
        self.__dict__.update(attributes)

    def cursor(self) -> FakeCursor:
        return FakeCursor(self)

    def commit(self) -> None:
        self.log.append(("commit",))

    def rollback(self) -> None:
        self.log.append(("rollback",))


@pytest.mark.parametrize("dialect", ["postgres", "mysql"])
def test_sends_the_shared_statements_with_values_in_order_and_commits(dialect: Any) -> None:
    connection = FakeConnection(row=("kept",))
    store = SQLStore(connection, dialect=dialect, clock=lambda: 1000.9)
    statements = sql_statements(dialect)
    assert "%s" in statements.get and "?" not in statements.get

    assert store.get("k") == "kept"
    store.set("k", "v", 60)
    store.purge_expired()
    store.create_table()
    assert connection.log == [
        ("execute", statements.get, ("k", 1000)), ("close",), ("commit",),
        ("execute", statements.set, ("k", "v", 1060)), ("close",), ("commit",),
        ("execute", statements.purge, (1000,)), ("close",), ("commit",),
        ("execute", statements.create_table, ()), ("close",), ("commit",),
    ]  # fmt: skip

    connection.log.clear()
    SQLStore(connection, dialect=dialect, ttl_seconds=5, clock=lambda: 1000).set("k", "v", 60)
    assert connection.log[0] == ("execute", statements.set, ("k", "v", 1005))


def test_reads_a_row_whatever_its_shape() -> None:
    for row, value in [
        (("v",), "v"),
        (["v"], "v"),
        ({"cache_value": "v"}, "v"),  # a dict cursor
        ((b"v \xc3\xa9",), "v é"),  # a driver that answers bytes
        (None, None),
        ((7,), None),
    ]:
        assert SQLStore(FakeConnection(row=row), dialect="mysql").get("k") == value


def test_does_not_commit_in_autocommit_and_rolls_back_after_an_error() -> None:
    quiet = FakeConnection(autocommit=True)
    SQLStore(quiet, dialect="postgres").set("k", "v", 60)
    assert [entry[0] for entry in quiet.log] == ["execute", "close"]

    # PyMySQL and mysqlclient have a method there, not a flag: they are committed.
    method = FakeConnection(autocommit=lambda on: None)
    SQLStore(method, dialect="mysql").set("k", "v", 60)
    assert [entry[0] for entry in method.log] == ["execute", "close", "commit"]

    failing = FakeConnection(fails=True)
    with pytest.raises(RuntimeError):
        SQLStore(failing, dialect="postgres").get("k")
    assert [entry[0] for entry in failing.log] == ["execute", "close", "rollback"]

    # Through a client it is a miss and a dropped write, never an error.
    mock, texts = api()
    heard: list[str] = []
    detoxify = client(
        mock, cache=SQLStore(failing, dialect="postgres"), on_cache_error=lambda _, op: heard.append(op)
    )
    assert detoxify.analyze("hi").scores.toxicity == 0.9
    assert heard == ["get", "set"]


def test_takes_a_function_for_a_pool() -> None:
    connection = FakeConnection(row=("v",))
    events: list[str] = []

    def plain() -> FakeConnection:
        events.append("asked")
        return connection

    @contextlib.contextmanager
    def lent() -> Iterator[FakeConnection]:
        events.append("lent")
        try:
            yield connection
        finally:
            events.append("returned")

    assert SQLStore(plain, dialect="postgres").get("k") == "v"
    store = SQLStore(lent, dialect="postgres")
    assert store.get("k") == "v"
    store.set("k", "v", 60)
    assert events == ["asked", "lent", "returned", "lent", "returned"]


def exercise(store: SQLStore, now: list[float]) -> None:
    """What a SQL store must do, against a real database. ``now`` is the store's clock."""
    key, other = detoxify_sh.cache_key(BASE, secrets.token_hex(8)), detoxify_sh.cache_key(BASE, "other")
    store.create_table()
    store.create_table()  # asked again, it does nothing
    try:
        assert store.get(key) is None
        store.set(key, "first", 60)
        store.set(key, VALUE + " é 日本語", 60)  # the second write replaces the first
        assert store.get(key) == VALUE + " é 日本語"
        now[0] += 59
        assert store.get(key) is not None
        store.set(other, "later", 60)
        now[0] += 1
        assert store.get(key) is None  # past its time, though the row is still there
        store.purge_expired()
        assert store.get(other) == "later"
        now[0] -= 60
        assert store.get(key) is None  # the row is gone

        mock, texts = api()
        text = secrets.token_hex(8)
        result = client(mock, cache=store).analyze(text)
        assert client(mock, cache=store).analyze(text) == result
        assert texts == [text]
    finally:
        store._run(f"DROP TABLE {store.statements.create_table.split()[5]}", ())


def unique_table() -> str:
    return f"detoxify_cache_test_{secrets.token_hex(6)}"


@pytest.mark.parametrize("autocommit", [False, True])
def test_sqlite_for_real(autocommit: bool) -> None:
    connection = sqlite3.connect(":memory:", isolation_level=None if autocommit else "")
    now = [1_000_000.0]
    exercise(SQLStore(connection, dialect="sqlite", table=unique_table(), clock=lambda: now[0]), now)
    assert not connection.in_transaction


def test_sqlite_from_another_thread_and_a_missing_table(tmp_path: Any) -> None:
    # No table: every call is a miss or a dropped write, reported, and the client goes on.
    store = SQLStore(sqlite3.connect(":memory:"), dialect="sqlite")
    mock, texts = api()
    heard: list[str] = []
    detoxify = client(mock, cache=store, on_cache_error=lambda _, op: heard.append(op))
    detoxify.analyze("hi")
    detoxify.analyze("hi")
    assert texts == ["hi", "hi"]
    assert heard == ["get", "set", "get", "set"]

    # A function that opens a connection where it is called suits sqlite3's one-thread rule.
    path = str(tmp_path / "cache.db")
    pooled = SQLStore(lambda: sqlite3.connect(path), dialect="sqlite")
    pooled.create_table()
    pooled.set("k", "v", 60)
    assert asyncio.run(asyncio.to_thread(pooled.get, "k")) == "v"


# Real stores, each only when its variable names one.

REDIS_URL = os.environ.get("DETOXIFY_TEST_REDIS_URL")
POSTGRES_URL = os.environ.get("DETOXIFY_TEST_POSTGRES_URL")
MYSQL_URL = os.environ.get("DETOXIFY_TEST_MYSQL_URL")


@pytest.mark.skipif(not REDIS_URL, reason="DETOXIFY_TEST_REDIS_URL is not set")
def test_redis_for_real() -> None:
    import redis

    assert REDIS_URL
    mock, texts = api()
    text = secrets.token_hex(12)
    key = detoxify_sh.cache_key(BASE, text)
    # As redis-py is by default (bytes), and asked to decode.
    for connection in (redis.Redis.from_url(REDIS_URL), redis.Redis.from_url(REDIS_URL, decode_responses=True)):
        try:
            result = client(mock, cache=RedisStore(connection)).analyze(text)
            assert client(mock, cache=RedisStore(connection)).analyze(text) == result
            assert 0 < connection.ttl(key) <= CACHE["ttlSeconds"]
            assert json.loads(connection.get(key)) == {"model": "original", "scores": SCORES}
            RedisStore(connection, ttl_seconds=30).set(key, VALUE, CACHE["ttlSeconds"])
            assert 0 < connection.ttl(key) <= 30
        finally:
            connection.delete(key)
            connection.close()
    assert texts == [text, text]  # once for each connection: the key was deleted between


@pytest.mark.skipif(not REDIS_URL, reason="DETOXIFY_TEST_REDIS_URL is not set")
def test_async_redis_for_real() -> None:
    import redis.asyncio

    assert REDIS_URL
    mock, texts = api()
    text = secrets.token_hex(12)
    key = detoxify_sh.cache_key(BASE, text)

    async def run() -> None:
        connection = redis.asyncio.Redis.from_url(REDIS_URL)
        try:
            store = AsyncRedisStore(connection)
            async with async_client(mock, cache=store) as first, async_client(mock, cache=store) as second:
                result = await first.analyze(text)
                assert await second.analyze(text) == result
            assert 0 < await connection.ttl(key) <= CACHE["ttlSeconds"]
        finally:
            await connection.delete(key)
            await connection.aclose()

    asyncio.run(run())
    assert texts == [text]


@pytest.mark.skipif(not POSTGRES_URL, reason="DETOXIFY_TEST_POSTGRES_URL is not set")
@pytest.mark.parametrize("autocommit", [False, True])
def test_postgres_for_real(autocommit: bool) -> None:
    import psycopg

    assert POSTGRES_URL
    now = [1_000_000.0]
    with psycopg.connect(POSTGRES_URL, autocommit=autocommit) as connection:
        store = SQLStore(connection, dialect="postgres", table=unique_table(), clock=lambda: now[0])
        # Before the table exists a call fails, and the connection must be usable afterwards.
        with pytest.raises(psycopg.Error):
            store.get("k")
        exercise(store, now)
        assert connection.info.transaction_status == psycopg.pq.TransactionStatus.IDLE


@pytest.mark.skipif(not POSTGRES_URL, reason="DETOXIFY_TEST_POSTGRES_URL is not set")
def test_postgres_through_a_function_and_dict_rows() -> None:
    import psycopg
    from psycopg.rows import dict_row

    assert POSTGRES_URL
    now = [1_000_000.0]

    # What a pool's connection() is: a context manager that lends a connection.
    @contextlib.contextmanager
    def lend() -> Iterator[Any]:
        with psycopg.connect(POSTGRES_URL, row_factory=dict_row) as connection:
            yield connection

    exercise(SQLStore(lend, dialect="postgres", table=unique_table(), clock=lambda: now[0]), now)


@pytest.mark.skipif(not POSTGRES_URL, reason="DETOXIFY_TEST_POSTGRES_URL is not set")
def test_an_async_store_of_one_s_own_over_postgres() -> None:
    # The README's example of a store written by hand, for a driver with coroutines.
    import psycopg

    assert POSTGRES_URL
    table = unique_table()
    sql = sql_statements("postgres", table=table)

    class PostgresStore:
        def __init__(self, connection: Any) -> None:
            self.connection = connection  # a psycopg.AsyncConnection, autocommit=True

        async def get(self, key: str) -> str | None:
            cursor = await self.connection.execute(sql.get, (key, int(time.time())))
            row = await cursor.fetchone()
            return row[0] if row else None

        async def set(self, key: str, value: str, ttl_seconds: int) -> None:
            await self.connection.execute(sql.set, (key, value, int(time.time()) + ttl_seconds))

    mock, texts = api()

    async def run() -> None:
        async with await psycopg.AsyncConnection.connect(POSTGRES_URL, autocommit=True) as connection:
            await connection.execute(sql.create_table)
            try:
                store = PostgresStore(connection)
                async with async_client(mock, cache=store) as first, async_client(mock, cache=store) as second:
                    result = await first.analyze("hi")
                    assert await second.analyze("hi") == result
            finally:
                await connection.execute(f"DROP TABLE {table}")

    asyncio.run(run())
    assert texts == ["hi"]


@pytest.mark.skipif(not MYSQL_URL, reason="DETOXIFY_TEST_MYSQL_URL is not set")
@pytest.mark.parametrize("autocommit", [False, True])
def test_mysql_or_mariadb_for_real(autocommit: bool) -> None:
    import pymysql

    assert MYSQL_URL
    url = urlsplit(MYSQL_URL)
    connection = pymysql.connect(
        host=url.hostname or "localhost",
        port=url.port or 3306,
        user=unquote(url.username or "root"),
        password=unquote(url.password or ""),
        database=url.path.lstrip("/"),
        charset="utf8mb4",
        autocommit=autocommit,
    )
    now = [1_000_000.0]
    try:
        exercise(SQLStore(connection, dialect="mysql", table=unique_table(), clock=lambda: now[0]), now)
    finally:
        connection.close()
