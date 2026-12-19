# frozen_string_literal: true

module DetoxifySh
  # The longest text the API takes in one request, in UTF-16 code units: a character above
  # U+FFFF counts as two, so this can be fewer than 12,000 of a String's own characters. It
  # is the limit when no model is named.
  MAX_TEXT_LENGTH = 12_000

  # The longest text each model takes. A model that costs more to run takes less at once.
  MAX_TEXT_LENGTHS = {
    "detoxify" => MAX_TEXT_LENGTH,
    "unbiased" => 2_000,
    "multilingual" => 12_000,
    "textdetox" => 1_500,
    "granite" => 12_000
  }.freeze

  # Where a text for this model is split: its own limit, or the default's for no model (nil)
  # and for one unknown here.
  def self.max_text_length_of(model)
    MAX_TEXT_LENGTHS.fetch(model, MAX_TEXT_LENGTH)
  end

  # A text as the segments it is sent in: itself when it is no longer than `limit`, otherwise
  # pieces of at most `limit`, each cut after a sentence where one ends in reach, else after a
  # word, else at the limit. Pieces that are only whitespace are left out.
  #
  # Lengths are counted in UTF-16 code units, as the API counts them, not in characters.
  def self.segments_of(text, limit = MAX_TEXT_LENGTH)
    Segments.of(text, limit)
  end

  # How a long text is cut. Ruby's strings are made of characters (code points), so the
  # counting in UTF-16 code units is done here by hand.
  module Segments
    # Characters that take two UTF-16 code units.
    WIDE = "\u{10000}-\u{10FFFF}"
    SENTENCE_END = /[.!?](?=[ \t\n\r])/
    SPACE = /[ \t\n\r]/
    BLANK = /\A[ \t\n\r]*\z/

    module_function

    def of(text, limit)
      # No text this short can be over the limit, so the usual text is never counted or copied.
      return [text] if text.length * 2 <= limit

      # A text that is not valid in its encoding is left for the request to refuse, as before.
      whole = text.encoding == Encoding::UTF_8 ? text : text.encode(Encoding::UTF_8)
      return [text] unless whole.valid_encoding?

      remaining = units(whole)
      return [text] if remaining <= limit

      segments = []
      rest = whole
      while remaining > limit
        segment = rest[0, cut_of(rest, limit)]
        segments << segment
        rest = rest[segment.length..]
        remaining -= units(segment)
      end
      segments << rest

      kept = segments.grep_v(BLANK)
      # A text that is all whitespace is sent as it is, for the API to refuse.
      kept.empty? ? [text] : kept
    end

    def units(text)
      text.length + text.count(WIDE)
    end

    # How many characters the first segment of `rest` has: the best place to cut within `limit`
    # code units.
    def cut_of(rest, limit)
      fitting = fitting_characters(rest, limit)
      # One character more than fits, because the whitespace that ends a sentence may be the
      # first thing left behind.
      sentence = rest[0, fitting + 1].rindex(SENTENCE_END)
      return sentence + 1 if sentence

      # Failing that, after the last word that fits.
      space = rest[0, fitting].rindex(SPACE)
      return space + 1 if space

      # Failing that, at the limit. Whole characters are counted, so none is ever parted.
      fitting
    end

    # How many whole characters from the start of `rest` fit in `limit` code units.
    def fitting_characters(rest, limit)
      head = rest[0, limit]
      return head.length if head.count(WIDE).zero?

      used = 0
      count = 0
      head.each_char do |character|
        used += character.ord > 0xFFFF ? 2 : 1
        break if used > limit

        count += 1
      end
      # Never none: a limit smaller than one character would otherwise cut nothing, forever.
      [count, 1].max
    end
  end
  private_constant :Segments
end
