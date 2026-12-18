from __future__ import annotations

from types import MappingProxyType
from typing import Mapping

#: The longest text the API takes in one request when no model is named, in UTF-16 code
#: units: a character beyond U+FFFF counts as two, so this is not always ``len(text)``.
MAX_TEXT_LENGTH = 12_000

#: The longest text each model takes. A model that costs more to run takes less at once.
MAX_TEXT_LENGTHS: Mapping[str, int] = MappingProxyType(
    {
        "original": MAX_TEXT_LENGTH,
        "unbiased": 2_000,
        "multilingual": 12_000,
        "textdetox": 1_500,
        "granite": 12_000,
    }
)


def max_text_length_of(model: str | None) -> int:
    """Where a text for this model is split: its own limit, or the default's for one unknown here."""
    return MAX_TEXT_LENGTH if model is None else MAX_TEXT_LENGTHS.get(model, MAX_TEXT_LENGTH)

_SPACES = " \t\n\r"
_SENTENCE_ENDS = ".!?"


def _units(text: str) -> int:
    """A text's length as the API counts it, in UTF-16 code units."""
    # Only worth a pass over the text when it has a character that counts as two.
    return len(text) + sum(character > "￿" for character in text) if _is_wide(text) else len(text)


def _is_wide(text: str) -> bool:
    return not text.isascii() and max(text) > "￿"


def _cut_of(text: str, start: int, limit: int, wide: bool) -> int:
    """Where the segment starting at ``start`` ends: the best place to cut within ``limit``."""
    # The characters that fit whole. One that would straddle the limit is left for the next
    # segment, so no character is ever parted.
    end = start + limit
    if wide:
        end, room = start, limit
        while room > 0:
            room -= 2 if text[end] > "￿" else 1
            if room >= 0:
                end += 1

    after_space = -1
    for at in range(end - 1, start - 1, -1):
        character = text[at]
        # After the last sentence that fits. More than the limit remains, so text[at + 1] exists.
        if character in _SENTENCE_ENDS and text[at + 1] in _SPACES:
            return at + 1
        if after_space == -1 and character in _SPACES:
            after_space = at + 1

    # Failing that, after the last word that fits; failing that, at the limit.
    return after_space if after_space != -1 else end


def segments_of(text: str, limit: int = MAX_TEXT_LENGTH) -> list[str]:
    """A text as the segments it is sent in.

    Itself when it is no longer than ``limit``, otherwise pieces of at most ``limit``, each
    cut after a sentence where one ends in reach, else after a word, else at the limit.
    Pieces that are only whitespace are left out. Lengths are in UTF-16 code units, as the
    API counts them, whatever the text is made of.
    """
    # A text of n characters is between n and 2n units, which settles most without counting.
    if len(text) * 2 <= limit:
        return [text]
    wide = _is_wide(text)
    remaining = _units(text) if wide else len(text)
    if remaining <= limit:
        return [text]
    segments: list[str] = []
    start = 0

    while remaining > limit:
        cut = _cut_of(text, start, limit, wide)
        segment = text[start:cut]
        segments.append(segment)
        remaining -= _units(segment) if wide else len(segment)
        start = cut
    segments.append(text[start:])

    kept = [segment for segment in segments if segment.strip(_SPACES)]

    # A text that is all whitespace is sent as it is, for the API to refuse.
    return kept if kept else [text]
