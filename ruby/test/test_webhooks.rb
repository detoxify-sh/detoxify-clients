# frozen_string_literal: true

require_relative "test_helper"
require "net/http"

WEBHOOKS = JSON.parse(File.read(File.join(CONFORMANCE, "webhooks.json"), encoding: "UTF-8"))

# webhooks.json is what every client must do with no request: a result's id, and checking a
# delivery. This client is checked against every vector in it.
class TestWebhooks < Minitest::Test
  VERIFICATIONS = WEBHOOKS.fetch("verifications")
  FIRST = VERIFICATIONS.first

  def plain(event)
    plain = {
      "id" => event.id, "type" => event.type, "created" => event.created,
      "environment" => event.environment, "resultId" => event.result_id
    }
    if event.result
      plain["result"] = { "model" => event.result.model, "scores" => event.result.scores.to_h.transform_keys(&:to_s) }
    end
    plain["error"] = { "code" => event.error.code, "message" => event.error.message } if event.error
    plain
  end

  def options(vector)
    chosen = { now: vector.fetch("now") }
    chosen[:tolerance] = vector["toleranceSeconds"] if vector.key?("toleranceSeconds")
    chosen
  end

  def refused
    yield
    flunk "the delivery was taken as genuine"
  rescue DetoxifySh::DetoxifyError => e
    e
  end

  def test_carries_the_apis_whitespace
    assert_equal WEBHOOKS.fetch("whitespace"), DetoxifySh.const_get(:WHITESPACE)
  end

  WEBHOOKS.fetch("resultIds").each_with_index do |vector, index|
    define_method("test_result_id_#{index}_#{vector['name'].gsub(/\W+/, '_')}") do
      assert_equal vector["id"], DetoxifySh.result_id(vector["text"], vector["model"])
      assert_equal vector["id"], DetoxifySh.result_id(vector["text"]) if vector["model"].nil?
    end
  end

  def test_result_id_takes_only_strings_and_changes_neither
    assert_raises(TypeError) { DetoxifySh.result_id(5) }
    assert_raises(TypeError) { DetoxifySh.result_id("hello", :unbiased) }
    assert_match(/\A[0-9a-f]{64}\z/, DetoxifySh.result_id(" hello ", "unbiased"))
  end

  def test_result_id_reads_a_text_in_another_encoding_as_its_characters
    text = "café au lait"
    assert_equal DetoxifySh.result_id(text), DetoxifySh.result_id(text.encode(Encoding::UTF_16LE))
  end

  VERIFICATIONS.each_with_index do |vector, index|
    define_method("test_verification_#{index}_#{vector['name'].gsub(/\W+/, '_')}") do
      verify = -> { DetoxifySh.verify_webhook(vector["secret"], vector["headers"], vector["body"], **options(vector)) }
      if vector["valid"]
        event = verify.call
        assert_kind_of DetoxifySh::WebhookEvent, event
        assert_equal vector["event"], plain(event)
        assert_predicate event, :frozen?
      else
        error = refused(&verify)
        assert_equal "DetoxifySh::DetoxifyError", error.class.name
        assert_equal ["invalid_webhook", nil], [error.code, error.status]
        # Nothing an attacker could use, or a log should not hold.
        refute_includes error.message, vector["secret"]
        refute_includes error.full_message, vector["secret"]
      end
    end
  end

  def test_the_message_never_holds_the_signature_that_was_expected
    wrong = VERIFICATIONS.find { |vector| vector["name"] == "the body changed" }
    expected = OpenSSL::HMAC.hexdigest(
      "SHA256", wrong["secret"],
      "#{wrong['headers']['webhook-id']}.#{wrong['headers']['webhook-timestamp']}.#{wrong['body']}"
    )
    error = refused { DetoxifySh.verify_webhook(wrong["secret"], wrong["headers"], wrong["body"], now: wrong["now"]) }
    assert_match(/signature does not match/, error.message)
    refute_includes error.message, expected
  end

  WEBHOOKS.fetch("signatures").each_with_index do |vector, index|
    define_method("test_accepts_signature_#{index}_of_the_vectors") do
      headers = {
        "webhook-id" => vector["id"], "webhook-timestamp" => vector["timestamp"].to_s,
        "webhook-signature" => vector["signature"]
      }
      # Genuine: whether it is also an event is the body's affair.
      begin
        DetoxifySh.verify_webhook(vector["secret"], headers, vector["body"], now: vector["timestamp"])
      rescue DetoxifySh::DetoxifyError => e
        assert_match(/is not an event/, e.message)
      end
    end
  end

  # Net::HTTP's own holder of headers, as a message of the standard library has them.
  class Message
    include Net::HTTPHeader

    def initialize(headers)
      initialize_http_header(headers)
    end
  end

  def test_takes_the_body_as_bytes_and_the_headers_however_they_are_held
    secret, headers, body, event = FIRST.values_at("secret", "headers", "body", "event")
    at = { now: FIRST["now"] }

    # The body as bytes, as a server that has not decoded it holds it.
    assert_equal event, plain(DetoxifySh.verify_webhook(secret, headers, body.b, **at))
    # A list for a header sent twice, as WEBrick holds them; symbols; a Rack environment.
    [
      headers.transform_values { |value| [value] },
      headers.to_h { |name, value| [name.tr("-", "_").to_sym, value] },
      headers.to_h { |name, value| ["HTTP_#{name.upcase.tr('-', '_')}", value] }.merge("REQUEST_METHOD" => "POST")
    ].each { |held| assert_equal event, plain(DetoxifySh.verify_webhook(secret, held, body, **at)) }
    # Anything that answers [] by a header's name, whatever its case inside.
    assert_equal event, plain(DetoxifySh.verify_webhook(secret, Message.new(headers), body, **at))
    lookup = Object.new
    lookup.define_singleton_method(:[]) { |name| headers[name] }
    assert_equal event, plain(DetoxifySh.verify_webhook(secret, lookup, body, **at))
  end

  def test_signs_the_bodys_bytes_whatever_encoding_the_string_claims
    vector = VERIFICATIONS.find { |entry| entry["name"] == "unicode in the body, signed as its bytes" }
    secret, headers, body, event = vector.values_at("secret", "headers", "body", "event")
    [Encoding::BINARY, Encoding::ISO_8859_1].each do |claimed|
      held = body.dup.force_encoding(claimed)
      assert_equal event, plain(DetoxifySh.verify_webhook(secret, headers, held, now: vector["now"]))
    end
  end

  def test_uses_the_clock_when_not_told_the_time_so_an_old_delivery_is_refused
    error = refused { DetoxifySh.verify_webhook(FIRST["secret"], FIRST["headers"], FIRST["body"]) }
    assert_equal "invalid_webhook", error.code
    assert_match(/timestamp/, error.message)
  end

  def test_takes_a_delivery_signed_now_by_the_clock
    secret = "whsec_test"
    body = FIRST["body"]
    timestamp = Time.now.to_i.to_s
    headers = {
      "webhook-id" => "dlv_1", "webhook-timestamp" => timestamp,
      "webhook-signature" => "v1=#{OpenSSL::HMAC.hexdigest('SHA256', secret, "dlv_1.#{timestamp}.#{body}")}"
    }
    assert_equal FIRST["event"], plain(DetoxifySh.verify_webhook(secret, headers, body))
  end

  def test_refuses_to_check_anything_without_a_secret_or_with_a_body_already_parsed
    ["", nil].each do |secret|
      error = refused { DetoxifySh.verify_webhook(secret, FIRST["headers"], FIRST["body"]) }
      assert_equal ["invalid_configuration", nil], [error.code, error.status]
    end
    assert_raises(TypeError) do
      DetoxifySh.verify_webhook(FIRST["secret"], FIRST["headers"], JSON.parse(FIRST["body"]), now: FIRST["now"])
    end
  end

  def test_an_event_shows_only_what_it_has
    event = DetoxifySh.verify_webhook(FIRST["secret"], FIRST["headers"], FIRST["body"], now: FIRST["now"])
    assert_equal %i[id type created environment result_id result], event.to_h.keys
    assert_nil event.error
  end
end
