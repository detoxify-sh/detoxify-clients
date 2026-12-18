defmodule DetoxifySh.Segments do
  @moduledoc false
  # How a text too long for one request is cut into the segments it is sent in.
  #
  # The API counts a text in UTF-16 code units, and every client cuts at the same places, so
  # lengths here are in those units and not in bytes, code points or graphemes: a code point
  # above U+FFFF counts 2. Cuts are byte offsets between code points, so none is ever parted.

  @max_text_length 12_000

  # A model that costs more to run takes less at once.
  @max_text_lengths %{
    "original" => @max_text_length,
    "unbiased" => 2_000,
    "multilingual" => 12_000,
    "textdetox" => 1_500,
    "granite" => 12_000
  }

  @doc "The longest text the API takes in one request, in UTF-16 code units, when no model is named."
  def max_text_length, do: @max_text_length

  @doc "The longest text each model takes."
  def max_text_lengths, do: @max_text_lengths

  @doc "Where a text for this model is split: its own limit, or the default's for one unknown here."
  @spec max_text_length_of(String.t() | nil) :: pos_integer()
  def max_text_length_of(model), do: Map.get(@max_text_lengths, model, @max_text_length)

  @doc """
  A text as the segments it is sent in: itself when it is no longer than `limit`, otherwise
  pieces of at most `limit`, each cut after a sentence where one ends in reach, else after
  a word, else at the limit. Pieces that are only whitespace are left out.
  """
  @spec segments_of(String.t(), pos_integer()) :: [String.t()]
  def segments_of(text, limit \\ @max_text_length)

  # A code point is never more UTF-16 code units than bytes, so this text fits unread.
  def segments_of(text, limit) when byte_size(text) <= limit, do: [text]

  # A limit of 1 could not hold a code point above U+FFFF at all.
  def segments_of(text, limit) when is_integer(limit) and limit >= 2 do
    case Enum.reject(split(text, limit), &blank?/1) do
      # A text that is all whitespace is sent as it is, for the API to refuse.
      [] -> [text]
      kept -> kept
    end
  end

  defp split(text, limit) do
    case cut_of(text, limit) do
      :fits ->
        [text]

      cut ->
        [binary_part(text, 0, cut) | split(binary_part(text, cut, byte_size(text) - cut), limit)]
    end
  end

  # Where the first segment of `text` ends, in bytes, or :fits when the text is no longer
  # than `limit`. One pass forward, remembering the last place of each kind seen so far.
  defp cut_of(text, limit), do: cut_of(text, text, limit, 0, false, nil, nil)

  defp cut_of(_text, <<>>, _limit, _units, _after_stop?, _sentence, _space), do: :fits

  defp cut_of(text, <<character::utf8, rest::binary>>, limit, units, after_stop?, sentence, space) do
    at = byte_size(text) - byte_size(rest)
    before = at - byte_size(<<character::utf8>>)
    space? = space?(character)
    # A sentence's end must be within the limit; the whitespace after it need not be.
    sentence = if after_stop? and space?, do: before, else: sentence
    units = units + if(character > 0xFFFF, do: 2, else: 1)

    if units > limit do
      # After the last sentence that fits; failing that, after the last word that fits;
      # failing that, before the first character that does not fit, which is at the limit
      # or, for one that would straddle it, one code unit sooner.
      sentence || space || before
    else
      space = if space?, do: at, else: space
      cut_of(text, rest, limit, units, character in [?., ?!, ??], sentence, space)
    end
  end

  defp space?(character), do: character in [?\s, ?\t, ?\n, ?\r]

  defp blank?(<<>>), do: true

  defp blank?(<<character, rest::binary>>) when character in [?\s, ?\t, ?\n, ?\r],
    do: blank?(rest)

  defp blank?(_segment), do: false
end
