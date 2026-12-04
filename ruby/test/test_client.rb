# frozen_string_literal: true

require_relative "test_helper"

class TestClient < Minitest::Test
  def test_defaults_to_production_and_trims_a_trailing_slash
    assert_equal "https://api.detoxify.sh", DetoxifySh::Client.new(api_key: nil).base_url
    assert_equal "https://api.example.test",
                 DetoxifySh::Client.new(api_key: nil, base_url: "https://api.example.test/").base_url
  end

  def test_nil_means_no_key_even_with_one_in_the_environment
    saved = ENV.fetch("DETOXIFY_API_KEY", nil)
    ENV["DETOXIFY_API_KEY"] = "dtx_from_env"
    assert_nil DetoxifySh::Client.new(api_key: nil).send(:headers)["authorization"]
    assert_equal "Bearer dtx_from_env", DetoxifySh::Client.new.send(:headers)["authorization"]
  ensure
    saved.nil? ? ENV.delete("DETOXIFY_API_KEY") : ENV["DETOXIFY_API_KEY"] = saved
  end

  def test_refuses_something_other_than_a_string
    assert_raises(TypeError) { DetoxifySh::Client.new(api_key: nil).analyze(42) }
  end

  def test_the_client_never_shows_its_key
    refute_includes DetoxifySh::Client.new(api_key: "dtx_secret").inspect, "dtx_secret"
  end

  def test_reads_retry_after_as_an_http_date_too
    later = (Time.now + 5).httpdate
    seconds = DetoxifySh::Client.new(api_key: nil).send(:parse_retry_after, later)
    assert_includes 4..6, seconds
  end

  def test_the_result_is_immutable
    result = DetoxifySh::AnalyzeResult.new(model: "original", scores: nil)
    refute_respond_to result, :model=
    assert_predicate result, :frozen?
  end

  def test_requiring_by_the_gems_name_works
    assert require_relative("../lib/detoxify-sh") || defined?(DetoxifySh::Client)
  end

  def test_the_gemspec_ships_the_library_and_signatures
    spec = Gem::Specification.load(File.expand_path("../detoxify-sh.gemspec", __dir__))
    assert_equal DetoxifySh::VERSION, spec.version.to_s
    assert_includes spec.files, "lib/detoxify_sh/client.rb"
    assert_includes spec.files, "lib/detoxify_sh/lru_cache.rb"
    assert_includes spec.files, "lib/detoxify_sh/segments.rb"
    assert_includes spec.files, "sig/detoxify_sh.rbs"
    assert_empty spec.runtime_dependencies
  end

  RESULT = DetoxifySh::AnalyzeResult.new(
    model: "original",
    scores: DetoxifySh::Scores.new(**DetoxifySh::SCORE_FIELDS.to_h { |field| [field, 0.1] })
  )

  # A client whose attempts answer with the given outcomes in turn (the last repeating), and the
  # texts it was asked to send.
  def recording(*outcomes, **options)
    client = DetoxifySh::Client.new(api_key: nil, **options)
    texts = []
    client.define_singleton_method(:attempt) do |body|
      texts << JSON.parse(body)["text"]
      outcomes[[texts.size - 1, outcomes.size - 1].min]
    end
    [client, texts]
  end

  def invalid
    [DetoxifySh::InvalidRequestError.new("No.", code: "invalid_request", status: 400), false]
  end

  def test_answers_the_same_text_again_from_memory_by_default
    client, texts = recording(RESULT)
    first = client.analyze("hi")
    assert_same first, client.analyze("hi")
    assert_equal ["hi"], texts
  end

  def test_calls_the_api_for_a_different_text
    client, texts = recording(RESULT)
    ["hi", "hi ", "Hi"].each { |text| client.analyze(text) }
    assert_equal ["hi", "hi ", "Hi"], texts
  end

  def test_does_not_keep_an_error
    client, texts = recording(invalid, RESULT)
    assert_raises(DetoxifySh::InvalidRequestError) { client.analyze("hi") }
    client.analyze("hi")
    client.analyze("hi")
    assert_equal %w[hi hi], texts
  end

  def test_a_text_changed_after_the_call_does_not_change_the_cache
    client, texts = recording(RESULT)
    text = +"hi"
    client.analyze(text)
    text << "!"
    client.analyze("hi")
    assert_equal ["hi"], texts
  end

  def test_the_cache_is_off_with_false_nil_or_max_size_0
    [false, nil, { max_size: 0 }].each do |cache|
      client, texts = recording(RESULT, cache: cache)
      client.analyze("hi")
      client.analyze("hi")
      assert_equal %w[hi hi], texts, cache.inspect
    end
  end

  def test_the_cache_follows_the_size_and_age_it_is_given
    now = 0
    client, texts = recording(RESULT, cache: { max_size: 1, max_age: 1, clock: -> { now } })
    client.analyze("a")
    client.analyze("b")
    client.analyze("a")
    now = 0.999
    client.analyze("a")
    now = 1
    client.analyze("a")
    assert_equal %w[a b a a], texts
  end

  def test_refuses_cache_settings_that_make_no_sense
    assert_raises(ArgumentError) { DetoxifySh::Client.new(cache: { max_size: -1 }) }
    assert_raises(ArgumentError) { DetoxifySh::Client.new(cache: { size: 5 }) }
    assert_raises(ArgumentError) { DetoxifySh::Client.new(cache: 5) }
  end

  def test_a_result_read_from_the_api_is_frozen_all_the_way_down
    result = DetoxifySh::Client.new(api_key: nil).send(:read_result, JSON.parse(
      JSON.generate({ model: "original", scores: DetoxifySh::SCORE_FIELDS.to_h { |field| [field, 0.1] } })
    ))
    assert_predicate result.model, :frozen?
    assert_predicate result.scores, :frozen?
  end
end
