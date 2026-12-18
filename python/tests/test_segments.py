from __future__ import annotations

import asyncio
import json
from typing import Any

import httpx
import pytest

import detoxify_sh
from detoxify_sh import MAX_TEXT_LENGTH
from detoxify_sh._segments import segments_of


def units(text: str) -> int:
    """A text's length in UTF-16 code units."""
    return len(text.encode("utf-16-le")) // 2


@pytest.mark.parametrize("text", ["", "hi", "   ", "a" * MAX_TEXT_LENGTH, "😀" * (MAX_TEXT_LENGTH // 2)])
def test_leaves_a_text_that_fits_alone_whatever_is_in_it(text: str) -> None:
    assert segments_of(text) == [text]


def test_cuts_after_the_last_sentence_that_fits_then_the_last_word_then_at_the_limit() -> None:
    assert segments_of("One two. Three four! Five six? Seven", 12) == [
        "One two.",
        " Three four!",
        " Five six?",
        " Seven",
    ]
    assert segments_of("alpha beta gamma delta", 12) == ["alpha beta ", "gamma delta"]
    assert segments_of("abcdefghij", 4) == ["abcd", "efgh", "ij"]


def test_does_not_take_a_full_stop_inside_a_word_or_number_for_a_sentences_end() -> None:
    assert segments_of("v1.2.3 costs 4.50 today ok", 16) == ["v1.2.3 costs ", "4.50 today ok"]


def test_never_parts_the_two_halves_of_one_character() -> None:
    assert segments_of("a" + "😀" * 5, 4) == ["a😀", "😀😀", "😀😀"]


def test_counts_a_character_beyond_the_bmp_as_two() -> None:
    # 9,000 characters, but 18,000 as the API counts them.
    segments = segments_of("😀" * 9_000)
    assert [units(segment) for segment in segments] == [MAX_TEXT_LENGTH, 6_000]
    # A sentence's end is found by the same count: "😀😀. " is 6, so two of them fit in 12.
    assert segments_of("😀😀. " * 3, 12) == ["😀😀. 😀😀.", " 😀😀. "]


def test_leaves_out_segments_that_are_only_whitespace_and_sends_an_all_blank_text_whole() -> None:
    assert segments_of("word " + " " * 10, 5) == ["word "]
    assert segments_of(" \n\t " * 4, 5) == [" \n\t " * 4]


def test_loses_nothing_but_blank_segments() -> None:
    text = "The quick brown fox. Jumps over! The lazy dog? " * 2_000
    assert "".join(segments_of(text)) == text
    assert all(units(segment) <= MAX_TEXT_LENGTH for segment in segments_of(text))


def scores(toxicity: float, insult: float) -> dict[str, float]:
    return {
        "toxicity": toxicity,
        "severe_toxicity": 0.1,
        "obscene": 0.1,
        "threat": 0.1,
        "insult": insult,
        "identity_attack": 0.1,
    }


def result(toxicity: float, insult: float) -> detoxify_sh.AnalyzeResult:
    return detoxify_sh.AnalyzeResult(model="original", scores=detoxify_sh.Scores(**scores(toxicity, insult)))


LONG = "First part. " * 900 + "Second part. " * 600


def answering(*answers: dict[str, float]) -> tuple[httpx.MockTransport, list[str]]:
    sent: list[str] = []

    def handle(request: httpx.Request) -> httpx.Response:
        sent.append(json.loads(request.content)["text"])
        return httpx.Response(200, json={"model": "original", "scores": answers[min(len(sent), len(answers)) - 1]})

    return httpx.MockTransport(handle), sent


def client_with(*answers: dict[str, float], **options: Any) -> tuple[detoxify_sh.Detoxify, list[str]]:
    mock, sent = answering(*answers)
    return detoxify_sh.Detoxify(None, http_client=httpx.Client(transport=mock), **options), sent


def test_a_long_text_is_sent_in_segments_and_analyze_returns_each_scores_highest() -> None:
    client, sent = client_with(scores(0.9, 0.2), scores(0.3, 0.7))
    assert client.analyze(LONG) == result(0.9, 0.7)
    assert len(sent) == 2
    assert "".join(sent) == LONG


def test_analyze_segments_gives_one_result_per_segment_and_a_list_of_one_for_a_short_text() -> None:
    client, _ = client_with(scores(0.9, 0.2), scores(0.3, 0.7))
    assert client.analyze_segments(LONG) == [result(0.9, 0.2), result(0.3, 0.7)]
    assert len(client.analyze_segments("short")) == 1


def test_splits_at_the_limit_of_the_model_in_force_and_at_the_default_for_one_it_does_not_know() -> None:
    limit = detoxify_sh.MAX_TEXT_LENGTHS["textdetox"]
    text = "Aaaa bbbb. " * 300
    assert limit < units(text) < MAX_TEXT_LENGTH
    client, sent = client_with(scores(0.1, 0.1), cache=False)
    client.analyze(text)
    client.analyze(text, model="original")
    client.analyze(text, model="a-later-model")
    assert sent == [text] * 3
    del sent[:]
    client.analyze_segments(text, model="textdetox")
    assert len(sent) > 1 and "".join(sent) == text
    assert all(units(segment) <= limit for segment in sent)


def test_analyze_returns_the_highest_of_each_score_the_first_segment_has() -> None:
    answers = [{"toxicity": 0.2}, {"toxicity": 0.8, "insult": 0.7}, {"toxicity": 0.5}]
    sent: list[str] = []

    def handle(request: httpx.Request) -> httpx.Response:
        sent.append(json.loads(request.content)["text"])
        return httpx.Response(200, json={"model": "textdetox", "scores": answers[len(sent) - 1]})

    client = detoxify_sh.Detoxify(None, http_client=httpx.Client(transport=httpx.MockTransport(handle)))
    text = "Aaaa bbbb. " * 300
    assert client.analyze(text, model="textdetox") == detoxify_sh.AnalyzeResult(
        model="textdetox", scores=detoxify_sh.Scores(toxicity=0.8)
    )
    assert len(sent) == 3


def test_returns_a_seventh_score_from_a_model_that_has_one_the_highest_among_segments() -> None:
    answers = [{**scores(0.1, 0.1), "sexual_explicit": each} for each in (0.2, 0.7)]
    sent: list[str] = []

    def handle(request: httpx.Request) -> httpx.Response:
        sent.append(json.loads(request.content)["text"])
        return httpx.Response(200, json={"model": "unbiased", "scores": answers[len(sent) - 1]})

    client = detoxify_sh.Detoxify(
        None, http_client=httpx.Client(transport=httpx.MockTransport(handle)), cache=False, model="unbiased"
    )
    # Longer than the model takes at once, so it is sent as two segments.
    text = "a" * 1_500 + " " + "b" * 1_500
    assert detoxify_sh.MAX_TEXT_LENGTHS["unbiased"] == 2_000
    assert client.analyze(text).scores.sexual_explicit == 0.7
    assert len(sent) == 2


def test_caches_each_segment_so_a_repeat_sends_nothing() -> None:
    client, sent = client_with(scores(0.9, 0.2), scores(0.3, 0.7))
    client.analyze(LONG)
    # The cache still holds each segment's own scores, not the highest that analyze returned.
    assert client.analyze(LONG) == result(0.9, 0.7)
    assert client.analyze_segments(LONG) == [result(0.9, 0.2), result(0.3, 0.7)]
    assert client.analyze(sent[1]) == result(0.3, 0.7)
    assert len(sent) == 2


def test_a_long_text_is_sent_whole_with_split_long_texts_off() -> None:
    client, sent = client_with(scores(0.1, 0.1), split_long_texts=False)
    assert len(client.analyze_segments(LONG)) == 1
    assert sent == [LONG]


def test_stops_at_the_first_segment_that_fails() -> None:
    sent: list[str] = []

    def handle(request: httpx.Request) -> httpx.Response:
        sent.append(json.loads(request.content)["text"])
        return httpx.Response(400, json={"error": {"code": "invalid_request", "message": "No."}})

    client = detoxify_sh.Detoxify(None, http_client=httpx.Client(transport=httpx.MockTransport(handle)))
    with pytest.raises(detoxify_sh.InvalidRequestError):
        client.analyze_segments(LONG)
    assert len(sent) == 1


def test_refuses_something_other_than_a_str_before_splitting() -> None:
    client, sent = client_with(scores(0.1, 0.1))
    with pytest.raises(TypeError):
        client.analyze_segments(42)  # type: ignore[arg-type]
    assert sent == []


def test_the_async_client_does_the_same() -> None:
    mock, sent = answering(scores(0.9, 0.2), scores(0.3, 0.7))
    whole, whole_sent = answering(scores(0.1, 0.1))

    async def run() -> None:
        async with detoxify_sh.AsyncDetoxify(None, http_client=httpx.AsyncClient(transport=mock)) as client:
            assert await client.analyze(LONG) == result(0.9, 0.7)
            assert await client.analyze_segments(LONG) == [result(0.9, 0.2), result(0.3, 0.7)]
            assert len(await client.analyze_segments("short")) == 1
        async with detoxify_sh.AsyncDetoxify(
            None, http_client=httpx.AsyncClient(transport=whole), split_long_texts=False
        ) as client:
            assert len(await client.analyze_segments(LONG)) == 1

    asyncio.run(run())
    # In order, one at a time, and the repeat answered from the cache.
    assert sent == [*segments_of(LONG), "short"]
    assert whole_sent == [LONG]
