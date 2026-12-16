# frozen_string_literal: true

require_relative "test_helper"

class TestSegments < Minitest::Test
  MAX = DetoxifySh::MAX_TEXT_LENGTH

  # A text's length as the API counts it, in UTF-16 code units.
  def units(text)
    text.encode(Encoding::UTF_16LE).bytesize / 2
  end

  def test_leaves_a_text_that_fits_alone_whatever_is_in_it
    ["", "hi", "   ", "a" * MAX, "😀" * (MAX / 2)].each do |text|
      segments = DetoxifySh.segments_of(text)
      assert_equal 1, segments.size
      assert_same text, segments.first
    end
  end

  def test_cuts_after_the_last_sentence_that_fits_then_after_the_last_word_then_at_the_limit
    assert_equal ["One two.", " Three four!", " Five six?", " Seven"],
                 DetoxifySh.segments_of("One two. Three four! Five six? Seven", 12)
    assert_equal ["alpha beta ", "gamma delta"], DetoxifySh.segments_of("alpha beta gamma delta", 12)
    assert_equal %w[abcd efgh ij], DetoxifySh.segments_of("abcdefghij", 4)
  end

  def test_does_not_take_a_full_stop_inside_a_word_or_number_for_a_sentences_end
    assert_equal ["v1.2.3 costs ", "4.50 today ok"], DetoxifySh.segments_of("v1.2.3 costs 4.50 today ok", 16)
  end

  def test_takes_a_sentence_that_ends_exactly_at_the_limit
    assert_equal ["abcdefg.", " hi"], DetoxifySh.segments_of("abcdefg. hi", 8)
  end

  def test_counts_utf16_code_units_and_never_parts_the_two_halves_of_one_character
    assert_equal ["a😀", "😀😀", "😀😀"], DetoxifySh.segments_of("a#{'😀' * 5}", 4)
    # 20,000 characters, but 40,000 code units.
    segments = DetoxifySh.segments_of("😀" * MAX)
    assert_equal [MAX, MAX], segments.map { |segment| units(segment) }
    # Characters of one code unit are not mistaken for two, however many bytes they take.
    assert_equal ["é" * MAX, "é"], DetoxifySh.segments_of("é" * (MAX + 1))
  end

  def test_leaves_out_segments_that_are_only_whitespace_and_sends_an_all_blank_text_whole
    assert_equal ["word "], DetoxifySh.segments_of("word #{' ' * 10}", 5)
    assert_equal [" \n\t " * 4], DetoxifySh.segments_of(" \n\t " * 4, 5)
  end

  def test_loses_nothing_but_blank_segments
    text = "The quick brown fox. Jumps over! The lazy dog? " * 2_000
    segments = DetoxifySh.segments_of(text)
    assert_equal text, segments.join
    assert(segments.all? { |segment| units(segment) <= MAX })
  end

  def test_counts_a_text_in_another_encoding_the_same_way
    text = ("word " * 5_000).encode(Encoding::UTF_16LE)
    assert_equal [MAX, 5_000], DetoxifySh.segments_of(text).map { |segment| units(segment) }
  end

  def scores(toxicity, insult)
    DetoxifySh::Scores.new(toxicity: toxicity, severe_toxicity: 0.1, obscene: 0.1, threat: 0.1,
                           insult: insult, identity_attack: 0.1)
  end

  def result(toxicity, insult)
    DetoxifySh::AnalyzeResult.new(model: "original", scores: scores(toxicity, insult))
  end

  LONG = ("First part. " * 1_500) + ("Second part. " * 1_000)

  # A client whose attempts answer with the given outcomes in turn (the last repeating), and the
  # texts it was asked to send.
  def recording(*outcomes, **options)
    client = DetoxifySh::Client.new(api_key: nil, **options)
    texts = []
    client.define_singleton_method(:attempt) do |_path, body, _key, _read|
      texts << JSON.parse(body)["text"]
      outcomes[[texts.size - 1, outcomes.size - 1].min]
    end
    [client, texts]
  end

  def test_a_long_text_is_sent_in_segments_and_analyze_returns_each_scores_highest
    client, texts = recording(result(0.9, 0.2), result(0.3, 0.7))
    answer = client.analyze(LONG)
    assert_equal 2, texts.size
    assert_equal LONG, texts.join
    assert_equal result(0.9, 0.7), answer
  end

  def test_analyze_segments_gives_one_result_per_segment_and_an_array_of_one_for_a_short_text
    client, = recording(result(0.9, 0.2), result(0.3, 0.7))
    assert_equal [result(0.9, 0.2), result(0.3, 0.7)], client.analyze_segments(LONG)
    assert_equal 1, client.analyze_segments("short").size
  end

  def test_caches_each_segment_so_a_repeat_sends_nothing
    client, texts = recording(result(0.9, 0.2), result(0.3, 0.7))
    first = client.analyze(LONG)
    assert_predicate first, :frozen?
    assert_predicate first.scores, :frozen?
    assert_equal first, client.analyze(LONG)
    assert_equal scores(0.9, 0.2), client.analyze_segments(LONG).first.scores
    # A segment met again on its own is the same entry.
    client.analyze(texts.last)
    assert_equal 2, texts.size
  end

  def test_stops_at_the_first_error
    refusal = [DetoxifySh::InvalidRequestError.new("No.", code: "invalid_request", status: 400), false]
    client, texts = recording(refusal, result(0.3, 0.7))
    assert_raises(DetoxifySh::InvalidRequestError) { client.analyze_segments(LONG) }
    assert_equal 1, texts.size
  end

  def test_is_sent_whole_with_split_long_texts_off
    client, texts = recording(result(0.1, 0.1), split_long_texts: false)
    refute client.split_long_texts
    assert_equal 1, client.analyze_segments(LONG).size
    assert_equal [LONG], texts
  end

  def test_refuses_something_other_than_a_string
    assert_raises(TypeError) { DetoxifySh::Client.new(api_key: nil).analyze_segments(42) }
  end
end
