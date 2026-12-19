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
    assert_nil DetoxifySh::Client.new(api_key: nil).send(:credential)
    assert_equal "dtx_from_env", DetoxifySh::Client.new.send(:credential)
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
    result = DetoxifySh::AnalyzeResult.new(model: "detoxify", scores: nil)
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

  # The six "detoxify" answers with; the seventh score is another model's.
  SIX = DetoxifySh::SCORE_FIELDS.first(6)
  RESULT = DetoxifySh::AnalyzeResult.new(
    model: "detoxify",
    scores: DetoxifySh::Scores.new(**SIX.to_h { |field| [field, 0.1] })
  )

  # A client whose attempts answer with the given outcomes in turn (the last repeating), and the
  # texts it was asked to send.
  def recording(*outcomes, **options)
    client = DetoxifySh::Client.new(api_key: nil, **options)
    texts = []
    client.define_singleton_method(:attempt) do |request, _key, _read|
      body = request.body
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

  ONE_SCORE = DetoxifySh::AnalyzeResult.new(model: "textdetox", scores: DetoxifySh::Scores.new(toxicity: 0.9))

  # A client that answers by the model it is asked for, and the bodies it was asked to send.
  def recording_bodies(**options)
    client = DetoxifySh::Client.new(api_key: nil, **options)
    bodies = []
    client.define_singleton_method(:attempt) do |request, _key, _read|
      body = request.body
      bodies << JSON.parse(body)
      bodies.last["model"] == "textdetox" ? ONE_SCORE : RESULT
    end
    [client, bodies]
  end

  def test_keeps_each_models_answer_for_a_text_apart_and_no_models_with_the_default_models
    client, bodies = recording_bodies
    2.times do
      assert_equal "detoxify", client.analyze("hi").model
      assert_equal({ toxicity: 0.9 }, client.analyze("hi", model: "textdetox").scores.to_h)
      assert_equal 6, client.analyze("hi", model: "detoxify").scores.to_h.size
    end
    # A text that looks like a model and a text is still only a text.
    client.analyze("9:textdetoxhi")
    client.analyze("textdetoxhi")

    assert_equal [
      { "text" => "hi" }, { "text" => "hi", "model" => "textdetox" },
      { "text" => "9:textdetoxhi" }, { "text" => "textdetoxhi" }
    ], bodies
  end

  def test_a_text_changed_after_a_call_that_names_a_model_does_not_change_the_cache
    client, bodies = recording_bodies(model: "textdetox")
    text = +"hi"
    client.analyze(text)
    text << "!"
    client.analyze("hi")
    assert_equal 1, bodies.size
  end

  def test_takes_a_model_for_every_call_which_a_call_may_replace_and_refuses_one_that_is_not_a_name
    client, bodies = recording_bodies(cache: false, model: "textdetox")
    assert_equal "textdetox", client.model
    assert_nil DetoxifySh::Client.new(api_key: nil).model
    client.analyze("hi")
    client.analyze("hi", model: "another")
    client.analyze_segments("hi", model: "a-third")
    client.analyze("hi", model: nil)
    assert_equal %w[textdetox another a-third textdetox], bodies.map { |body| body["model"] }

    ["", 7, :textdetox].each do |model|
      assert_equal "invalid_configuration", configuration { DetoxifySh::Client.new(api_key: nil, model: model) }
      assert_equal "invalid_configuration", configuration { client.analyze("hi", model: model) }
    end
    assert_equal 4, bodies.size
  end

  def test_a_score_the_model_does_not_return_is_nil_and_left_out_of_to_h
    scores = ONE_SCORE.scores
    assert_in_delta 0.9, scores.toxicity
    DetoxifySh::SCORE_FIELDS.drop(1).each { |field| assert_nil scores.public_send(field) }
    assert_equal({ toxicity: 0.9 }, scores.to_h)
    assert_equal({ "toxicity" => 0.9 }, scores.to_h { |field, score| [field.to_s, score] })
    assert_equal SIX, RESULT.scores.to_h.keys
    assert_raises(ArgumentError) { DetoxifySh::Scores.new(insult: 0.1) }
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
      JSON.generate({ model: "detoxify", scores: SIX.to_h { |field| [field, 0.1] } })
    ))
    assert_predicate result.model, :frozen?
    assert_predicate result.scores, :frozen?
  end

  # Client mode.

  EXPIRED = [
    DetoxifySh::AuthenticationError.new("Expired.", code: "publishable_key_expired", status: 401), false
  ].freeze

  # A client in client mode whose attempts are answered by the block, which is given the key
  # each was sent with.
  def keyed(publishable_key, **options, &answer)
    client = DetoxifySh::Client.new(mode: :client, publishable_key: publishable_key, cache: false, **options)
    client.define_singleton_method(:attempt) { |_request, key, _read| answer.call(key) }
    client
  end

  def configuration
    yield
    "no error"
  rescue DetoxifySh::DetoxifyError => e
    assert_nil e.status
    e.code
  end

  def with_environment_key(value)
    saved = ENV.fetch("DETOXIFY_API_KEY", nil)
    ENV["DETOXIFY_API_KEY"] = value
    yield
  ensure
    saved.nil? ? ENV.delete("DETOXIFY_API_KEY") : ENV["DETOXIFY_API_KEY"] = saved
  end

  def test_the_mode_is_server_unless_asked_for
    assert_equal :server, DetoxifySh::Client.new(api_key: nil).mode
    assert_equal :client, DetoxifySh::Client.new(mode: :client).mode
    assert_equal :client, DetoxifySh::Client.new(mode: "client").mode
  end

  def test_refuses_a_mode_it_does_not_know
    assert_equal "invalid_configuration", configuration { DetoxifySh::Client.new(mode: :browser) }
    assert_equal "invalid_configuration", configuration { DetoxifySh::Client.new(mode: 1) }
  end

  def test_a_publishable_key_means_client_mode
    with_environment_key("dtx_from_env") do
      by_string = DetoxifySh::Client.new(publishable_key: "dtxp_app")
      by_callable = DetoxifySh::Client.new(publishable_key: -> { "dtxp_fetched" })
      assert_equal %i[client client], [by_string.mode, by_callable.mode]
      assert_equal "dtxp_app", by_string.send(:credential)
      assert_equal "dtxp_fetched", by_callable.send(:credential)
    end
    # So an API key beside it is refused, as anywhere in client mode.
    assert_equal "invalid_configuration",
                 configuration { DetoxifySh::Client.new(api_key: "dtx_k", publishable_key: "dtxp_k") }
  end

  def test_client_mode_never_reads_the_environment
    with_environment_key("dtx_from_env") do
      assert_nil DetoxifySh::Client.new(mode: :client).send(:credential)
      assert_equal "dtxp_app",
                   DetoxifySh::Client.new(mode: :client, publishable_key: "dtxp_app").send(:credential)
    end
  end

  def test_client_mode_refuses_an_api_key_wherever_it_is_given
    assert_equal "invalid_configuration", configuration { DetoxifySh::Client.new(mode: :client, api_key: "dtx_k") }
    assert_equal "invalid_configuration",
                 configuration { DetoxifySh::Client.new(mode: :client, publishable_key: "dtx_k") }
    assert_equal "invalid_configuration", configuration { DetoxifySh::Client.new(mode: :client, publishable_key: 42) }
  end

  def test_server_mode_refuses_a_publishable_key_wherever_it_is_given
    assert_equal "invalid_configuration", configuration { DetoxifySh::Client.new(api_key: "dtxp_k") }
    assert_equal "invalid_configuration",
                 configuration { DetoxifySh::Client.new(mode: :server, api_key: "dtx_k", publishable_key: "dtxp_k") }
    assert_equal "invalid_configuration",
                 configuration { DetoxifySh::Client.new(mode: :server, publishable_key: -> { "dtxp_k" }) }
    with_environment_key("dtxp_misplaced") do
      assert_equal "invalid_configuration", configuration { DetoxifySh::Client.new }
    end
  end

  def test_never_puts_a_refused_key_in_the_error
    [
      -> { DetoxifySh::Client.new(mode: :client, api_key: "dtx_secret_value") },
      -> { DetoxifySh::Client.new(mode: :client, publishable_key: "dtx_secret_value") },
      -> { DetoxifySh::Client.new(api_key: "dtxp_secret_value") }
    ].each do |make|
      error = assert_raises(DetoxifySh::DetoxifyError, &make)
      refute_includes error.full_message, "secret_value"
      refute_includes error.inspect, "secret_value"
    end
  end

  def test_the_client_never_shows_its_publishable_key
    refute_includes DetoxifySh::Client.new(mode: :client, publishable_key: "dtxp_secret").inspect, "dtxp_secret"
  end

  def test_minting_is_for_server_mode_with_an_api_key
    assert_equal "invalid_configuration",
                 configuration { DetoxifySh::Client.new(mode: :client).create_publishable_key }
    assert_equal "invalid_configuration",
                 configuration { DetoxifySh::Client.new(api_key: nil).create_publishable_key }
  end

  def test_minting_sends_only_what_is_given_and_is_never_cached
    client = DetoxifySh::Client.new(api_key: "dtx_k")
    sent = []
    client.define_singleton_method(:attempt) do |request, key, read|
      sent << [request.path, JSON.parse(request.body), key]
      read.call({ "id" => "pk_1", "publishable_key" => "dtxp_1", "expires_at" => "2030-01-01T00:00:00.000Z" })
    end

    minted = client.create_publishable_key(device_key: "thumbprint", max_units: 5)
    client.create_publishable_key

    assert_equal [
      ["/v1/publishable-keys", { "device_key" => "thumbprint", "max_units" => 5 }, "dtx_k"],
      ["/v1/publishable-keys", {}, "dtx_k"]
    ], sent
    assert_equal ["pk_1", "dtxp_1", "2030-01-01T00:00:00.000Z"], [minted.id, minted.key, minted.expires_at]
    assert_equal [nil, nil, nil, nil], [minted.allowed_origins, minted.device_key, minted.max_units, minted.label]
    assert_predicate minted, :frozen?
  end

  def test_fetches_a_key_once_for_calls_made_together_and_keeps_it_for_later_ones
    fetches = 0
    seen = Queue.new
    source = lambda do
      fetches += 1
      sleep 0.05
      "dtxp_#{fetches}"
    end
    client = keyed(source) do |key|
      seen << key
      RESULT
    end

    %w[a b c].map { |text| Thread.new { client.analyze(text) } }.each(&:join)
    client.analyze("d")

    assert_equal 1, fetches
    assert_equal ["dtxp_1"] * 4, Array.new(seen.size) { seen.pop }
  end

  def test_replaces_an_expired_key_once_for_calls_that_find_it_expired_together
    fetches = 0
    # The first key is refused only once all three calls have sent it, so each finds it expired.
    sent_first = Queue.new
    release = Queue.new
    source = lambda do
      fetches += 1
      sleep 0.05 if fetches > 1
      "dtxp_#{fetches}"
    end
    client = keyed(source) do |key|
      next RESULT unless key == "dtxp_1"

      sent_first << true
      release.pop
      EXPIRED
    end

    threads = %w[a b c].map { |text| Thread.new { client.analyze(text) } }
    3.times { sent_first.pop }
    3.times { release << true }
    threads.each(&:join)

    assert_equal 2, fetches
  end

  def test_replaces_an_expired_key_at_once_without_a_wait_or_a_retry
    keys = %w[dtxp_1 dtxp_2]
    delays = []
    seen = []
    client = keyed(-> { keys.shift }, max_retries: 0, sleep: ->(seconds) { delays << seconds }) do |key|
      seen << key
      key == "dtxp_1" ? EXPIRED : RESULT
    end

    assert_same RESULT, client.analyze("hi")
    assert_equal %w[dtxp_1 dtxp_2], seen
    assert_empty delays
  end

  def test_refuses_an_api_key_its_key_source_returns_without_sending_it
    calls = 0
    client = keyed(-> { "dtx_leaked_from_the_server" }) do
      calls += 1
      RESULT
    end

    error = assert_raises(DetoxifySh::DetoxifyError) { client.analyze("hi") }
    assert_equal "invalid_configuration", error.code
    refute_includes error.full_message, "leaked"
    assert_equal 0, calls
  end

  def test_passes_on_what_its_key_source_raises_and_asks_again_next_time
    failing = true
    source = lambda do
      raise IOError, "your server said no" if failing

      "dtxp_ok"
    end
    client = keyed(source) { RESULT }

    error = assert_raises(IOError) { client.analyze("hi") }
    assert_equal "your server said no", error.message
    failing = false
    assert_same RESULT, client.analyze("hi")
  end

  def test_raises_an_expired_fixed_key_as_an_authentication_error
    attempts = 0
    client = keyed("dtxp_fixed") do
      attempts += 1
      EXPIRED
    end

    assert_raises(DetoxifySh::AuthenticationError) { client.analyze("hi") }
    assert_equal 1, attempts
  end

  def test_any_object_that_answers_call_can_fetch_the_key
    source = Object.new
    def source.call = "dtxp_from_an_object"
    seen = []
    client = keyed(source) do |key|
      seen << key
      RESULT
    end

    client.analyze("hi")
    assert_equal ["dtxp_from_an_object"], seen
  end
end
