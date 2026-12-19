# frozen_string_literal: true

require_relative "test_helper"

# Asynchronous calls: what the conformance cases cannot show of them.
class TestAsync < Minitest::Test
  RESULT = DetoxifySh::AnalyzeResult.new(model: "detoxify", scores: DetoxifySh::Scores.new(toxicity: 0.1))
  PENDING = DetoxifySh::AsyncResult.new(id: "abc", status: "pending")

  # A client whose attempts are answered as the API would: a submission for a body with an
  # environment, scores for one without. And the environment each was sent with.
  def recording(**options)
    client = DetoxifySh::Client.new(api_key: "dtx_test", **options)
    sent = []
    client.define_singleton_method(:attempt) do |request, _key, read|
      body = JSON.parse(request.body)
      sent << body.fetch("environment", "none")
      next RESULT unless body.key?("environment")

      read.call({ "id" => "a" * 64, "status" => "pending", "environment" => body["environment"] })
    end
    [client, sent]
  end

  # A client that sends nothing: an attempt fails the test.
  def silent(**options)
    client = DetoxifySh::Client.new(api_key: "dtx_test", **options)
    client.define_singleton_method(:attempt) { |*| raise "nothing should be sent" }
    client
  end

  # A client whose results are always pending, and the waits it made.
  def waiting
    waits = []
    client = DetoxifySh::Client.new(api_key: "dtx_test", sleep: ->(seconds) { waits << seconds })
    client.define_singleton_method(:attempt) { |*| PENDING }
    [client, waits]
  end

  def test_submit_is_never_answered_from_the_cache_and_never_fills_it
    client, sent = recording

    # A result in the cache is not an answer to submit: the call must reach the API.
    client.analyze("hello")
    2.times { client.submit("hello", environment: "production") }
    assert_equal %w[none production production], sent

    # And a submission is not a result: analyze of a text only submitted still asks.
    client.submit("another", environment: "production")
    client.analyze("another")
    assert_equal %w[production none], sent.drop(3)
  end

  def test_submit_neither_reads_nor_writes_a_store
    store = Object.new
    calls = []
    store.define_singleton_method(:get) do |key|
      calls << [:get, key]
      nil
    end
    store.define_singleton_method(:set) { |key, _value, _ttl| calls << [:set, key] }
    client, = recording(cache: store)

    client.submit("hello", environment: "production")
    client.submit_large("hello", environment: "production")
    assert_empty calls
  end

  def test_a_submission_is_what_the_api_answered_and_cannot_be_changed
    client, = recording
    submission = client.submit("hello", environment: "development", model: "unbiased")
    assert_equal ["a" * 64, "pending", "development"], [submission.id, submission.status, submission.environment]
    assert_predicate submission, :frozen?
    assert_predicate submission.id, :frozen?
  end

  def test_sends_a_get_with_no_body_and_no_content_type_for_a_result
    name = "get_result_pending"
    uri = URI("#{SERVER_URL}/_requests/#{name}")
    Net::HTTP.start(uri.host, uri.port) { |connection| connection.send_request("DELETE", uri.path) }
    client = DetoxifySh::Client.new(api_key: "dtx_test", base_url: "#{SERVER_URL}/case/#{name}")

    found = client.get_result("abc")
    assert_equal "pending", found.status
    assert_predicate found, :pending?
    assert_equal({ id: found.id, status: "pending" }, found.to_h)

    request = JSON.parse(Net::HTTP.get(uri)).fetch(0)
    assert_equal ["GET", "/v1/results/abc", ""], request.values_at("method", "path", "body")
    assert_nil request["headers"]["content-type"]
    assert_equal "Bearer dtx_test", request["headers"]["authorization"]
  end

  def test_a_result_is_never_cached
    client = DetoxifySh::Client.new(api_key: "dtx_test")
    asked = 0
    client.define_singleton_method(:attempt) do |_request, _key, read|
      asked += 1
      read.call({ "id" => "abc", "status" => "completed",
                  "result" => { "model" => "detoxify", "scores" => { "toxicity" => 0.5 } } })
    end

    first = client.get_result("abc")
    client.get_result("abc")
    assert_equal 2, asked
    assert_predicate first, :completed?
    assert_in_delta 0.5, first.result.scores.toxicity
    assert_nil first.error
  end

  def test_refuses_a_call_that_names_no_environment_or_a_text_or_an_id_that_is_not_a_string_before_sending
    client = silent

    assert_raises(ArgumentError) { client.submit("hello") }
    assert_raises(ArgumentError) { client.submit("hello", environment: "") }
    assert_raises(TypeError) { client.submit("hello", environment: nil) }
    assert_raises(TypeError) { client.submit(5, environment: "production") }
    assert_raises(ArgumentError) { client.submit_large("hello") }
    assert_raises(TypeError) { client.submit_large("hello", environment: 7) }
    assert_raises(ArgumentError) { client.get_result("") }
    assert_raises(TypeError) { client.get_result(nil) }
    assert_raises(TypeError) { client.wait_for_result(:abc) }
    assert_raises(ArgumentError) { client.wait_for_result("abc", timeout: -1) }
    assert_raises(ArgumentError) { client.wait_for_result("abc", timeout: nil) }
  end

  def test_refuses_a_model_that_is_not_a_name_before_sending
    error = assert_raises(DetoxifySh::DetoxifyError) { silent.submit("hello", environment: "production", model: "") }
    assert_equal "invalid_configuration", error.code
  end

  def test_the_id_is_one_segment_of_the_path_whatever_it_holds
    client = DetoxifySh::Client.new(api_key: "dtx_test")
    paths = []
    client.define_singleton_method(:attempt) do |request, _key, _read|
      paths << [request.verb, request.path, request.body]
      PENDING
    end

    ["a/b c?é", "../analyze", "A-z0.9_~", "100%"].each { |id| client.get_result(id) }
    assert_equal [
      ["GET", "/v1/results/a%2Fb%20c%3F%C3%A9", nil],
      ["GET", "/v1/results/..%2Fanalyze", nil],
      ["GET", "/v1/results/A-z0.9_~", nil],
      ["GET", "/v1/results/100%25", nil]
    ], paths
  end

  def test_waits_half_a_second_then_twice_as_long_each_time_up_to_five
    client, waits = waiting
    error = assert_raises(DetoxifySh::DetoxifyError) { client.wait_for_result("abc", timeout: 30) }
    assert_equal [0.5, 1, 2, 4, 5, 5, 5, 5], waits
    assert_equal "wait_timeout", error.code
    assert_match(/27\.5 seconds/, error.message)
  end

  def test_waits_a_minute_unless_told_otherwise
    client, waits = waiting
    assert_raises(DetoxifySh::DetoxifyError) { client.wait_for_result("abc") }
    assert_equal 60, DetoxifySh::DEFAULT_WAIT_TIMEOUT
    assert_operator waits.sum, :<=, 60
    assert_operator waits.sum + 5, :>, 60
  end

  def test_says_how_long_it_waited_when_it_gives_up
    client, waits = waiting
    error = assert_raises(DetoxifySh::DetoxifyError) { client.wait_for_result("abc", timeout: 1) }
    assert_equal "DetoxifySh::DetoxifyError", error.class.name
    assert_equal ["wait_timeout", nil], [error.code, error.status]
    assert_includes error.message, "0.5 seconds"
    assert_equal [0.5], waits
  end

  def test_no_time_to_wait_asks_once
    client, waits = waiting
    error = assert_raises(DetoxifySh::DetoxifyError) { client.wait_for_result("abc", timeout: 0) }
    assert_includes error.message, "0 seconds"
    assert_empty waits
  end

  # Ruby has no token to cancel with: a wait ends when what it waits in is stopped.
  def test_the_wait_stops_when_its_sleep_raises
    client = DetoxifySh::Client.new(api_key: "dtx_test", sleep: ->(_seconds) { raise Interrupt, "enough" })
    asked = 0
    client.define_singleton_method(:attempt) do |*|
      asked += 1
      PENDING
    end

    error = assert_raises(Interrupt) { client.wait_for_result("abc") }
    assert_equal "enough", error.message
    assert_equal 1, asked
  end

  def test_asynchronous_calls_are_for_server_mode
    client = DetoxifySh::Client.new(mode: :client, publishable_key: "dtxp_secret")
    client.define_singleton_method(:attempt) { |*| raise "nothing should be sent" }
    [
      -> { client.submit("hello", environment: "production") },
      -> { client.submit_large("hello", environment: "production") },
      -> { client.get_result("abc") },
      -> { client.wait_for_result("abc") }
    ].each do |call|
      error = assert_raises(DetoxifySh::DetoxifyError, &call)
      assert_equal ["invalid_configuration", nil], [error.code, error.status]
      refute_includes error.message, "dtxp_secret"
    end
  end

  def test_a_plan_without_asynchronous_calls_is_a_permission_error
    assert_equal DetoxifySh::PermissionDeniedError, DetoxifySh.error_class_for("plan_required")
    assert_equal DetoxifySh::DetoxifyError, DetoxifySh.error_class_for("not_found")
  end

  def test_the_gemspec_ships_the_webhook_helpers
    spec = Gem::Specification.load(File.expand_path("../detoxify-sh.gemspec", __dir__))
    assert_includes spec.files, "lib/detoxify_sh/webhooks.rb"
  end
end
