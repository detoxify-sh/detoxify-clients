# frozen_string_literal: true

require_relative "test_helper"
require "socket"

# Plays every case in conformance/cases.json against this client. The rules for a
# runner are at the top of that file.
class TestConformance < Minitest::Test
  API_KEY = CASES.fetch("apiKey")
  USER_AGENT = Regexp.new(CASES.fetch("userAgent"))
  # What this client has of the things a case may require. It signs no device proofs: Ruby
  # runs on servers, which mint keys locked to a device but are not that device.
  HAS = [].freeze

  # A case's text: its `text`, then each of its `repeat` runs.
  def text_of(entry)
    entry.fetch("text", "") + entry.fetch("repeat", []).map { |run| run["unit"] * run["times"] }.join
  end

  # A text's length as the API counts it, in UTF-16 code units.
  def units(text)
    text.encode(Encoding::UTF_16LE).bytesize / 2
  end

  def plain(result)
    { "model" => result.model, "scores" => result.scores.to_h.transform_keys(&:to_s) }
  end

  def test_carries_the_apis_longest_text
    assert_equal CASES.fetch("maxTextLength"), DetoxifySh::MAX_TEXT_LENGTH
    assert_equal CASES.fetch("maxTextLengths"), DetoxifySh::MAX_TEXT_LENGTHS
  end

  def closed_port
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server.close
    port
  end

  def http(method, path)
    uri = URI("#{SERVER_URL}#{path}")
    Net::HTTP.start(uri.host, uri.port) { |connection| connection.send_request(method, uri.path) }
  end

  def with_environment(entry)
    saved = ENV.fetch("DETOXIFY_API_KEY", nil)
    ENV.delete("DETOXIFY_API_KEY")
    entry.fetch("env", {}).each { |name, value| ENV[name] = value }
    yield
  ensure
    saved.nil? ? ENV.delete("DETOXIFY_API_KEY") : ENV["DETOXIFY_API_KEY"] = saved
  end

  # The client, and for a case with publishableKeys the count of how often it asked for one.
  def client_for(entry, delays, fetches)
    options = entry.fetch("client")
    chosen = {
      base_url: entry["connect"] == "refused" ? "http://127.0.0.1:#{closed_port}" : "#{SERVER_URL}/case/#{entry['name']}",
      sleep: ->(seconds) { delays << seconds }
    }
    chosen[:api_key] = options["apiKey"] if options.key?("apiKey")
    chosen[:max_retries] = options["maxRetries"] if options.key?("maxRetries")
    chosen[:timeout] = options["timeoutMs"] / 1000.0 if options.key?("timeoutMs")
    chosen[:split_long_texts] = options["splitLongTexts"] if options.key?("splitLongTexts")
    chosen[:mode] = options["mode"].to_sym if options.key?("mode")
    chosen[:model] = options["model"] if options.key?("model")
    chosen[:publishable_key] = options["publishableKey"] if options.key?("publishableKey")
    if options.key?("publishableKeys")
      keys = options["publishableKeys"]
      chosen[:publishable_key] = lambda do
        fetches << true
        keys[[fetches.size - 1, keys.size - 1].min]
      end
    end
    DetoxifySh::Client.new(**chosen)
  end

  # Every key a case uses: none may appear in an error.
  def secrets_of(entry)
    options = entry.fetch("client")
    [API_KEY, options["publishableKey"], *options.fetch("publishableKeys", [])].compact
  end

  def call(client, entry)
    # What one call is given beside the text: its own model, when the case has one.
    named = entry.fetch("call", {}).slice("model").transform_keys(&:to_sym)
    case entry["method"]
    when "createPublishableKey" then client.create_publishable_key(**params_of(entry))
    when "submit" then client.submit(text_of(entry), environment: entry.fetch("environment"), **named)
    when "submitLarge" then client.submit_large(text_of(entry), environment: entry.fetch("environment"), **named)
    when "getResult" then client.get_result(entry.fetch("id"))
    when "waitForResult" then client.wait_for_result(entry.fetch("id"), **wait_of(entry))
    when "analyzeSegments" then client.analyze_segments(text_of(entry), **named)
    else client.analyze(text_of(entry), **named)
    end
  end

  # How long a case's wait may take, when it says: the client's own default otherwise.
  def wait_of(entry)
    entry.key?("waitTimeoutMs") ? { timeout: entry["waitTimeoutMs"] / 1000.0 } : {}
  end

  def plain_submission(submission)
    { "id" => submission.id, "status" => submission.status, "environment" => submission.environment }
  end

  def plain_async(found)
    plain = { "id" => found.id, "status" => found.status }
    plain["result"] = plain(found.result) if found.result
    plain["error"] = { "code" => found.error.code, "message" => found.error.message } if found.error
    plain
  end

  PARAMS = {
    "expiresIn" => :expires_in, "allowedOrigins" => :allowed_origins, "deviceKey" => :device_key,
    "maxUnits" => :max_units, "label" => :label
  }.freeze

  def params_of(entry)
    entry.fetch("params").to_h { |name, value| [PARAMS.fetch(name), value] }
  end

  def plain_key(key)
    {
      "id" => key.id, "key" => key.key, "expiresAt" => key.expires_at,
      "allowedOrigins" => key.allowed_origins, "deviceKey" => key.device_key,
      "maxUnits" => key.max_units, "label" => key.label
    }
  end

  def check_error(expected, error, secrets)
    assert_kind_of DetoxifySh.const_get(expected["class"]), error
    assert_equal "DetoxifySh::#{expected['class']}", error.class.name
    assert_equal(
      expected.slice("code", "status", "helpUrl", "details", "retryAfter"),
      {
        "code" => error.code, "status" => error.status, "helpUrl" => error.help_url,
        "details" => error.details&.map { |detail| { "path" => detail.path, "message" => detail.message } },
        "retryAfter" => error.retry_after
      }
    )
    assert_equal expected["message"], error.message if expected.key?("message")
    secrets.each do |secret|
      refute_includes error.message, secret
      refute_includes error.inspect, secret
      refute_includes error.full_message, secret
    end
  end

  def check_delays(planned, delays)
    assert_equal planned.length, delays.length
    planned.each_with_index do |want, retry_number|
      if want == "backoff"
        assert_operator delays[retry_number], :>=, 0.25 * (2**retry_number)
        assert_operator delays[retry_number], :<=, 0.75 * (2**retry_number)
      else
        assert_equal want, delays[retry_number]
      end
    end
  end

  def check_requests(entry)
    expected = entry.fetch("expect")
    requests = JSON.parse(http("GET", "/_requests/#{entry['name']}").body)
    assert_equal expected["attempts"], requests.length unless expected["attempts"].nil?
    minting = entry["method"] == "createPublishableKey"
    fetching = %w[getResult waitForResult].include?(entry["method"])
    requests.each do |request|
      if fetching
        # A GET for the id as one segment of the path, with the key, and nothing in a body.
        assert_equal "GET", request["method"]
        assert_equal expected.fetch("request", {}).fetch("path") { "/v1/results/#{entry['id']}" }, request["path"]
        assert_equal "", request["body"]
        assert_nil request["headers"]["content-type"]
      else
        assert_equal "POST", request["method"]
        assert_equal minting ? "/v1/publishable-keys" : "/v1/analyze", request["path"]
        assert_match(%r{\Aapplication/json}, request["headers"]["content-type"])
      end
      assert_match USER_AGENT, request["headers"]["user-agent"]
      # This client signs no device proofs, so it must never send one.
      assert_nil request["headers"]["dpop"]
    end
    if expected.key?("authorizations")
      assert_equal expected["authorizations"], requests.map { |request| request["headers"]["authorization"] }
    end
    if minting
      check_mint_bodies(expected, requests)
    elsif !fetching
      check_texts(entry, requests)
    end
    return unless expected.fetch("request", {}).key?("authorization")

    want = expected["request"]["authorization"]
    want.nil? ? assert_nil(requests[0]["headers"]["authorization"]) : assert_equal(want, requests[0]["headers"]["authorization"])
  end

  def check_mint_bodies(expected, requests)
    want = expected.fetch("request", {}).fetch("body", {})
    requests.each { |request| assert_equal want, JSON.parse(request["body"]) }
  end

  def check_texts(entry, requests)
    expected = entry.fetch("expect")
    text = text_of(entry)
    # The model in force: the call's, else the client's, else none, and then none is sent.
    model = entry.fetch("call", {})["model"] || entry.fetch("client")["model"]
    bodies = requests.map { |request| JSON.parse(request["body"]) }
    submitting = %w[submit submitLarge].include?(entry["method"])
    assert_equal expected["request"]["body"], bodies[0] if expected.fetch("request", {}).key?("body")
    # An environment is sent by submit, the one the call named, and by nothing else.
    assert_equal requests.map { submitting ? entry["environment"] : nil }, bodies.map { |body| body["environment"] }
    keys = ["text", *("model" if model), *("environment" if submitting)].sort
    assert_equal expected.fetch("models") { requests.map { model } }, bodies.map { |body| body["model"] }
    sent = bodies.map do |body|
      assert_equal keys, body.keys.sort
      # Compared with ==, not assert_equal, whose message would print both long texts.
      assert body["text"] == text, "a request's text is not the case's" unless expected.key?("segments")
      body["text"]
    end
    return unless expected.key?("segments")

    assert_equal expected["segments"], sent.map { |segment| units(segment) }
    assert text.start_with?(sent.join), "the segments joined are not the start of the text"
  end

  CASES.fetch("cases").each do |entry|
    define_method("test_#{entry['name']}") do
      lacking = entry.fetch("requires", []) - HAS
      skip "needs #{lacking.join(', ')}" unless lacking.empty?

      http("DELETE", "/_requests/#{entry['name']}")
      delays = []
      fetches = []
      # Making the client is part of the case: a setup the client refuses is its outcome.
      outcome = with_environment(entry) do
        call(client_for(entry, delays, fetches), entry)
      rescue DetoxifySh::DetoxifyError => e
        e
      end

      expected = entry.fetch("expect")
      if expected.key?("results")
        assert_kind_of Array, outcome
        assert_equal expected["results"], outcome.map { |result| plain(result) }
      elsif expected.key?("publishableKey")
        assert_kind_of DetoxifySh::PublishableKey, outcome
        assert_equal expected["publishableKey"], plain_key(outcome)
      elsif expected.key?("submission")
        assert_kind_of DetoxifySh::Submission, outcome
        assert_equal expected["submission"], plain_submission(outcome)
      elsif expected.key?("submissions")
        assert_kind_of Array, outcome
        assert_equal expected["submissions"], outcome.map { |submission| plain_submission(submission) }
      elsif expected.key?("asyncResult")
        assert_kind_of DetoxifySh::AsyncResult, outcome
        assert_equal expected["asyncResult"], plain_async(outcome)
      elsif expected.key?("result")
        assert_kind_of DetoxifySh::AnalyzeResult, outcome
        assert_equal expected["result"], plain(outcome)
      else
        check_error(expected["error"], outcome, secrets_of(entry))
      end
      assert_equal expected["keyFetches"], fetches.size if expected.key?("keyFetches")
      check_delays(expected.fetch("delays", []), delays)
      check_requests(entry)
    end
  end
end
