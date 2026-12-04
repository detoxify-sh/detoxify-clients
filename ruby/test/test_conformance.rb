# frozen_string_literal: true

require_relative "test_helper"
require "socket"

# Plays every case in conformance/cases.json against this client. The rules for a
# runner are at the top of that file.
class TestConformance < Minitest::Test
  API_KEY = CASES.fetch("apiKey")
  USER_AGENT = Regexp.new(CASES.fetch("userAgent"))

  # A case's text: its `text`, then each of its `repeat` runs.
  def text_of(entry)
    entry["text"] + entry.fetch("repeat", []).map { |run| run["unit"] * run["times"] }.join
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

  def client_for(entry, delays)
    options = entry.fetch("client")
    chosen = {
      base_url: entry["connect"] == "refused" ? "http://127.0.0.1:#{closed_port}" : "#{SERVER_URL}/case/#{entry['name']}",
      sleep: ->(seconds) { delays << seconds }
    }
    chosen[:api_key] = options["apiKey"] if options.key?("apiKey")
    chosen[:max_retries] = options["maxRetries"] if options.key?("maxRetries")
    chosen[:timeout] = options["timeoutMs"] / 1000.0 if options.key?("timeoutMs")
    chosen[:split_long_texts] = options["splitLongTexts"] if options.key?("splitLongTexts")
    DetoxifySh::Client.new(**chosen)
  end

  def check_error(expected, error)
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
    refute_includes error.message, API_KEY
    refute_includes error.inspect, API_KEY
    refute_includes error.full_message, API_KEY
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
    text = text_of(entry)
    sent = requests.map do |request|
      assert_equal "POST", request["method"]
      assert_equal "/v1/analyze", request["path"]
      assert_match(%r{\Aapplication/json}, request["headers"]["content-type"])
      assert_match USER_AGENT, request["headers"]["user-agent"]
      body = JSON.parse(request["body"])
      assert_equal ["text"], body.keys
      # Compared with ==, not assert_equal, whose message would print both long texts.
      assert body["text"] == text, "a request's text is not the case's" unless expected.key?("segments")
      body["text"]
    end
    if expected.key?("segments")
      assert_equal expected["segments"], sent.map { |segment| units(segment) }
      assert text.start_with?(sent.join), "the segments joined are not the start of the text"
    end
    return unless expected.fetch("request", {}).key?("authorization")

    want = expected["request"]["authorization"]
    want.nil? ? assert_nil(requests[0]["headers"]["authorization"]) : assert_equal(want, requests[0]["headers"]["authorization"])
  end

  CASES.fetch("cases").each do |entry|
    define_method("test_#{entry['name']}") do
      http("DELETE", "/_requests/#{entry['name']}")
      delays = []
      outcome = with_environment(entry) do
        client = client_for(entry, delays)
        entry["method"] == "analyzeSegments" ? client.analyze_segments(text_of(entry)) : client.analyze(text_of(entry))
      rescue DetoxifySh::DetoxifyError => e
        e
      end

      expected = entry.fetch("expect")
      if expected.key?("results")
        assert_kind_of Array, outcome
        assert_equal expected["results"], outcome.map { |result| plain(result) }
      elsif expected.key?("result")
        assert_kind_of DetoxifySh::AnalyzeResult, outcome
        assert_equal expected["result"], plain(outcome)
      else
        check_error(expected["error"], outcome)
      end
      check_delays(expected.fetch("delays", []), delays)
      check_requests(entry)
    end
  end
end
