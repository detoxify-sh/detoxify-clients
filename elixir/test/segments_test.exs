defmodule DetoxifySh.SegmentsTest do
  use ExUnit.Case, async: true

  import DetoxifySh.Segments, only: [segments_of: 1, segments_of: 2]

  @limit DetoxifySh.max_text_length()

  # A text's length as the API counts it, by encoding: two bytes a code unit.
  defp utf16_length(text),
    do: div(byte_size(:unicode.characters_to_binary(text, :utf8, :utf16)), 2)

  test "the limit is 20,000" do
    assert @limit == 20_000
  end

  test "leaves a text that fits alone, whatever is in it" do
    for text <- ["", "hi", "   ", String.duplicate("a", @limit)] do
      assert segments_of(text) == [text]
    end
  end

  test "cuts after the last sentence that fits, then after the last word, then at the limit" do
    assert segments_of("One two. Three four! Five six? Seven", 12) ==
             ["One two.", " Three four!", " Five six?", " Seven"]

    assert segments_of("alpha beta gamma delta", 12) == ["alpha beta ", "gamma delta"]
    assert segments_of("abcdefghij", 4) == ["abcd", "efgh", "ij"]
  end

  test "takes a sentence's end at the limit when the whitespace after it is just past it" do
    assert segments_of("One two three. Four", 14) == ["One two three.", " Four"]
  end

  test "does not take a full stop inside a word or number for a sentence's end" do
    assert segments_of("v1.2.3 costs 4.50 today ok", 16) == ["v1.2.3 costs ", "4.50 today ok"]
  end

  test "never parts the two halves of one character" do
    assert segments_of("a" <> String.duplicate("😀", 5), 4) == ["a😀", "😀😀", "😀😀"]
  end

  test "counts UTF-16 code units, not bytes, code points or graphemes" do
    # Each is one code unit and two or three bytes: all of it fits.
    text = String.duplicate("é", 6) <> String.duplicate("語", 6)
    assert segments_of(text, 12) == [text]

    # Two graphemes, three code points, four code units and seven bytes.
    unit = "e\u0301😀"
    assert segments_of(String.duplicate(unit, 4), 8) == [unit <> unit, unit <> unit]

    # 20,000 code units in 10,000 code points and 40,000 bytes is one request's worth.
    emoji = String.duplicate("😀", div(@limit, 2))
    assert segments_of(emoji) == [emoji]
    assert segments_of(emoji <> "a") == [emoji, "a"]
  end

  test "leaves out segments that are only whitespace, and sends an all-blank text whole" do
    assert segments_of("word " <> String.duplicate(" ", 10), 5) == ["word "]

    blank = String.duplicate(" \n\t ", 4)
    assert segments_of(blank, 5) == [blank]
  end

  test "loses nothing but blank segments" do
    text = String.duplicate("The quick brown fox. Jumps over! The lazy dog? ", 2_000)
    segments = segments_of(text)

    assert Enum.join(segments) == text
    assert Enum.all?(segments, &(utf16_length(&1) <= @limit))
  end
end
