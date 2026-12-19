# frozen_string_literal: true

require_relative "test_helper"

CACHE = JSON.parse(File.read(File.join(CONFORMANCE, "cache.json"), encoding: "UTF-8"))

# A store in a Hash that remembers what it was asked.
class MemoryStore
  attr_reader :entries, :calls

  def initialize
    @entries = {}
    @calls = []
  end

  def get(key)
    @calls << [:get, key]
    @entries[key]
  end

  def set(key, value, ttl_seconds)
    @calls << [:set, key, value, ttl_seconds]
    @entries[key] = value
  end
end

module StoreTesting
  RESULT = DetoxifySh::AnalyzeResult.new(
    model: "original",
    scores: DetoxifySh::Scores.new(toxicity: 0.9, severe_toxicity: 0.1, obscene: 0.8, threat: 0.01,
                                   insult: 0.7, identity_attack: 0.02)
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

  def result_of(json)
    DetoxifySh::AnalyzeResult.new(
      model: json["model"],
      scores: DetoxifySh::Scores.new(**json["scores"].transform_keys(&:to_sym).transform_values(&:to_f))
    )
  end
end

class TestStore < Minitest::Test
  include StoreTesting

  def test_the_constants_are_the_shared_ones
    assert_equal CACHE["keyPrefix"], DetoxifySh::Store::KEY_PREFIX
    assert_equal CACHE["ttlSeconds"], DetoxifySh::Store::DEFAULT_TTL_SECONDS
    assert_equal CACHE["ttlSeconds"], DetoxifySh::LRUCache::DEFAULT_MAX_AGE
    assert_in_delta CACHE["timeoutMs"] / 1000.0, DetoxifySh::Store::DEFAULT_TIMEOUT
  end

  def test_the_gem_ships_the_stores_and_still_depends_on_nothing
    spec = Gem::Specification.load(File.expand_path("../detoxify-sh.gemspec", __dir__))
    %w[store redis_store sql_store].each { |name| assert_includes spec.files, "lib/detoxify_sh/#{name}.rb" }
    assert_empty spec.runtime_dependencies
  end

  # An example without a model is a request that names none.
  def test_makes_the_shared_keys
    assert(CACHE["keys"].any? { |example| example["model"] })
    CACHE["keys"].each do |example|
      given = example.values_at("baseUrl", "text", "model")
      assert example["key"].start_with?(CACHE["keyPrefix"])
      assert_equal example["key"], DetoxifySh::Store.key(*given), example["text"]
      assert_equal example["key"], DetoxifySh::Store.key("#{given[0]}//", given[1].encode(Encoding::UTF_16LE), given[2])
    end
  end

  def test_no_model_and_the_default_model_named_have_one_key
    base = "https://api.example.test"
    assert_equal DetoxifySh::Store.key(base, "hello"), DetoxifySh::Store.key(base, "hello", "original")
    refute_equal DetoxifySh::Store.key(base, "hello"), DetoxifySh::Store.key(base, "hello", "textdetox")
  end

  def test_an_answer_of_the_default_model_with_toxicity_alone_is_a_result
    assert_equal DetoxifySh::AnalyzeResult.new(model: "original", scores: DetoxifySh::Scores.new(toxicity: 0.4)),
                 DetoxifySh::Store.decode('{"model":"original","scores":{"toxicity":0.4}}')
  end

  def test_a_key_is_of_the_texts_utf8_bytes_whatever_its_encoding
    example = CACHE["keys"].find { |entry| entry["text"].include?("café") }
    assert_equal example["key"], DetoxifySh::Store.key(example["baseUrl"], example["text"].encode(Encoding::UTF_16LE))
  end

  def test_reads_the_shared_values
    CACHE["values"].each do |example|
      assert_equal result_of(example["result"]), DetoxifySh::Store.decode(example["value"])
    end
  end

  def test_an_invalid_value_is_no_result
    CACHE["invalidValues"].each { |value| assert_nil DetoxifySh::Store.decode(value), value }
    [nil, 7, :toxic, { "model" => "original" }, "\xFF".b].each { |value| assert_nil DetoxifySh::Store.decode(value) }
  end

  def test_writes_a_value_compactly_and_reads_it_back
    value = DetoxifySh::Store.encode(RESULT)
    assert_equal CACHE["values"].first["value"], value
    assert_equal RESULT, DetoxifySh::Store.decode(value)
  end

  def test_writes_only_the_scores_a_result_has_in_the_apis_order
    one = DetoxifySh::AnalyzeResult.new(model: "textdetox", scores: DetoxifySh::Scores.new(toxicity: 0.9))
    some = DetoxifySh::AnalyzeResult.new(model: "a-later-model", scores: DetoxifySh::Scores.new(insult: 0.7, toxicity: 0.9))

    assert_equal '{"model":"textdetox","scores":{"toxicity":0.9}}', DetoxifySh::Store.encode(one)
    assert_includes CACHE["values"].map { |example| example["value"] }, DetoxifySh::Store.encode(one)
    assert_equal '{"model":"a-later-model","scores":{"toxicity":0.9,"insult":0.7}}', DetoxifySh::Store.encode(some)
    CACHE["values"].each do |example|
      result = result_of(example["result"])
      assert_equal result, DetoxifySh::Store.decode(DetoxifySh::Store.encode(result))
    end
  end

  def test_keeps_each_models_results_under_keys_of_their_own_and_no_models_with_the_default_models
    store = MemoryStore.new
    one = DetoxifySh::AnalyzeResult.new(model: "textdetox", scores: DetoxifySh::Scores.new(toxicity: 0.9))
    client = DetoxifySh::Client.new(api_key: nil, cache: store, base_url: "https://api.example.test")
    bodies = []
    client.define_singleton_method(:attempt) do |request, _key, _read|
      body = request.body
      bodies << JSON.parse(body)
      bodies.last["model"] == "textdetox" ? one : RESULT
    end

    # Each twice: the second is answered by the store, one entry each. The default named is
    # no model named, so it is never sent.
    2.times do
      assert_equal RESULT, client.analyze("hello")
      assert_equal one, client.analyze("hello", model: "textdetox")
      assert_equal RESULT, client.analyze("hello", model: "original")
    end

    assert_equal [{ "text" => "hello" }, { "text" => "hello", "model" => "textdetox" }], bodies
    assert_equal(
      {
        DetoxifySh::Store.key("https://api.example.test", "hello") => DetoxifySh::Store.encode(RESULT),
        DetoxifySh::Store.key("https://api.example.test", "hello", "textdetox") =>
          '{"model":"textdetox","scores":{"toxicity":0.9}}'
      },
      store.entries
    )
    assert_equal [CACHE["keyPrefix"]] * 2, store.entries.keys.map { |key| key[0, 12] }
    assert_empty store.entries.keys - CACHE["keys"].map { |example| example["key"] }
  end

  def test_a_client_given_a_store_keeps_results_there_and_not_in_memory
    store = MemoryStore.new
    client, texts = recording(RESULT, cache: store, base_url: "https://api.example.test/")
    assert_equal RESULT, client.analyze("hello")
    assert_equal RESULT, client.analyze("hello")
    key = CACHE["keys"].find { |entry| entry["baseUrl"] == "https://api.example.test" }["key"]

    assert_equal ["hello"], texts
    assert_nil client.instance_variable_get(:@cache)
    assert_equal [[:get, key], [:set, key, DetoxifySh::Store.encode(RESULT), CACHE["ttlSeconds"]], [:get, key]],
                 store.calls
  end

  def test_two_clients_share_a_hit_in_either_mode
    store = MemoryStore.new
    first, sent_by_first = recording(RESULT, cache: store)
    second, sent_by_second = recording(RESULT, cache: store, mode: :client, publishable_key: "dtxp_test")
    other, sent_by_other = recording(RESULT, cache: store, base_url: "https://api.example.test")
    first.analyze("hello")

    assert_equal RESULT, second.analyze("hello")
    assert_equal ["hello"], sent_by_first
    assert_empty sent_by_second
    other.analyze("hello")
    assert_equal ["hello"], sent_by_other
  end

  def test_a_store_never_holds_the_text
    store = MemoryStore.new
    client, = recording(RESULT, cache: store)
    client.analyze("a secret sentence")

    refute_includes store.calls.flatten.join(" "), "secret"
    assert_match(/\A#{Regexp.escape(CACHE['keyPrefix'])}[0-9a-f]{64}\z/, store.entries.keys.first)
  end

  def test_each_segment_of_a_long_text_has_a_key_of_its_own
    store = MemoryStore.new
    client, texts = recording(RESULT, cache: store)
    client.analyze("word " * (DetoxifySh::MAX_TEXT_LENGTH / 4))

    assert_operator texts.size, :>, 1
    assert_equal texts.map { |text| DetoxifySh::Store.key(client.base_url, text) }, store.entries.keys
  end

  def test_an_error_is_not_kept
    store = MemoryStore.new
    refused = [DetoxifySh::InvalidRequestError.new("No.", code: "invalid_request", status: 400), false]
    client, texts = recording(refused, RESULT, cache: store)
    assert_raises(DetoxifySh::InvalidRequestError) { client.analyze("hi") }
    assert_empty store.entries
    client.analyze("hi")
    client.analyze("hi")

    assert_equal %w[hi hi], texts
  end

  def test_a_value_that_is_not_a_result_is_a_miss_and_is_replaced
    (CACHE["invalidValues"] + [42, [1]]).each do |value|
      store = MemoryStore.new
      client, texts = recording(RESULT, cache: store)
      key = DetoxifySh::Store.key(client.base_url, "hi")
      store.entries[key] = value

      assert_equal RESULT, client.analyze("hi")
      assert_equal ["hi"], texts
      assert_equal DetoxifySh::Store.encode(RESULT), store.entries[key]
    end
  end

  def test_minting_never_touches_the_store
    store = MemoryStore.new
    client = DetoxifySh::Client.new(api_key: "dtx_test", cache: store)
    key = DetoxifySh::PublishableKey.new(id: "pk_1", key: "dtxp_1", expires_at: "2030-01-01T00:00:00Z",
                                         allowed_origins: nil, device_key: nil, max_units: nil, label: nil)
    client.define_singleton_method(:attempt) { |*| key }
    2.times { assert_equal key, client.create_publishable_key }

    assert_empty store.calls
  end

  # A store whose every call raises.
  class BrokenStore
    def get(_key) = raise(IOError, "the store is down")
    def set(_key, _value, _ttl_seconds) = raise(IOError, "the store is down")
  end

  def test_a_store_that_raises_is_a_miss_and_is_reported
    heard = []
    client, texts = recording(RESULT, cache: BrokenStore.new,
                                      on_cache_error: ->(error, operation) { heard << [error.class, operation] })
    2.times { assert_equal RESULT, client.analyze("hi") }

    assert_equal %w[hi hi], texts
    assert_equal [[IOError, :get], [IOError, :set]] * 2, heard
  end

  def test_a_store_that_raises_is_silent_without_a_hook
    client, = recording(RESULT, cache: BrokenStore.new)
    assert_silent { assert_equal RESULT, client.analyze("hi") }
  end

  def test_a_hook_that_raises_does_not_fail_the_call
    client, = recording(RESULT, cache: BrokenStore.new, on_cache_error: ->(*) { raise "the hook is broken too" })
    assert_equal RESULT, client.analyze("hi")
  end

  # A store whose calls do not answer until released.
  class HangingStore < MemoryStore
    attr_reader :gate

    def initialize
      super
      @gate = Queue.new
    end

    def get(key)
      @gate.pop
      super
    end
  end

  def test_a_store_that_hangs_is_a_miss_within_the_limit_and_is_skipped_until_it_answers
    store = HangingStore.new
    heard = []
    client, texts = recording(RESULT, cache: store, cache_timeout: 0.05,
                                      on_cache_error: ->(error, operation) { heard << [error.class, operation] })
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    3.times { assert_equal RESULT, client.analyze("hi") }

    # One wait, not one for each call: while the first get is out, the store is left alone.
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1
    assert_equal %w[hi hi hi], texts
    assert_equal [[Timeout::Error, :get], [Timeout::Error, :set]] * 3, heard
    assert_empty store.calls

    late = client.instance_variable_get(:@store_late).dup
    store.gate.close
    late.each(&:join)
    assert_equal RESULT, client.analyze("hi")
    assert_equal RESULT, client.analyze("hi")
    assert_equal %w[hi hi hi hi], texts
  ensure
    store.gate.close
  end

  def test_a_slow_set_is_dropped
    store = MemoryStore.new
    store.define_singleton_method(:set) { |*| sleep 0.5 }
    heard = []
    client, = recording(RESULT, cache: store, cache_timeout: 0.05, on_cache_error: ->(_, operation) { heard << operation })

    assert_equal RESULT, client.analyze("hi")
    assert_equal [:set], heard
  end

  def test_without_a_limit_the_store_is_called_on_the_callers_thread
    store = MemoryStore.new
    threads = []
    store.define_singleton_method(:get) do |key|
      threads << Thread.current
      super(key)
    end
    client, = recording(RESULT, cache: store, cache_timeout: nil)
    client.analyze("hi")
    limited, = recording(RESULT, cache: store)
    limited.analyze("hi")

    assert_equal Thread.current, threads.first
    refute_equal Thread.current, threads.last
  end

  def test_refuses_a_limit_that_makes_no_sense
    [0, -1, "1"].each do |limit|
      assert_raises(ArgumentError) { DetoxifySh::Client.new(api_key: nil, cache_timeout: limit) }
    end
  end

  def test_something_that_is_not_a_store_is_still_refused
    assert_raises(ArgumentError) { DetoxifySh::Client.new(api_key: nil, cache: Object.new) }
  end
end
