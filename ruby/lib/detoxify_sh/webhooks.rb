# frozen_string_literal: true

require "digest"
require "json"
require "openssl"

# What an asynchronous call needs that is not a request: the id a text's result has, and
# checking that a webhook delivery is genuine. Neither needs a client, a key or a mode, so
# both are the module's own methods.
module DetoxifySh
  # What a delivery says happened: a result is ready, or the call could not be scored.
  #
  # `id` is this delivery's id, the same on every retry: drop one you have already handled.
  # `type` is "analysis.completed" or "analysis.failed"; or a type newer than this client, as
  # sent. `created` is when the result was ready, ISO 8601. `environment` is the one the call
  # named. `result_id` is the id the call was answered with (Submission#id). `result` is the
  # scores, on "analysis.completed": what `analyze` would have answered (an AnalyzeResult);
  # nil otherwise. `error` says why, on "analysis.failed" (a Failure); nil otherwise.
  WebhookEvent = Data.define(:id, :type, :created, :environment, :result_id, :result, :error) do
    def initialize(id:, type:, created:, environment:, result_id:, result: nil, error: nil)
      super
    end

    # Only what the event has, so that what is printed or compared is what there is.
    def to_h(&)
      present = super(&nil).compact
      block_given? ? present.to_h(&) : present
    end
  end

  # How far a delivery's timestamp may be from now unless told otherwise, in seconds.
  DEFAULT_WEBHOOK_TOLERANCE = 300

  # The code points the API treats as whitespace when it cleans a text: JavaScript's, listed
  # here and not left to `\s` or `strip`, so that it is the same list every client carries.
  WHITESPACE = [
    0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x20, 0xa0, 0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005,
    0x2006, 0x2007, 0x2008, 0x2009, 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff
  ].freeze
  WHITESPACE_RUN = Regexp.new("[#{WHITESPACE.map { |point| format('\\u{%X}', point) }.join}]+").freeze
  WEBHOOK_HEADERS = %w[webhook-id webhook-timestamp webhook-signature].freeze
  private_constant :WHITESPACE, :WHITESPACE_RUN, :WEBHOOK_HEADERS

  class << self
    # The id the result of scoring `text` with `model` has: what `submit` answers with for
    # them, computed here without a request. With it you can tell which text a webhook's
    # delivery is about without keeping the ids you were given.
    #
    # It is the SHA-256, in hex, of the model's name, a zero byte and the text as the API
    # cleans it. No model named is the default model ("detoxify").
    def result_id(text, model = nil)
      raise TypeError, "result_id takes the text, as a String." unless text.is_a?(String)
      raise TypeError, "result_id takes the model's name, as a String." unless model.nil? || model.is_a?(String)

      named = (model || Store::DEFAULT_MODEL).encode(Encoding::UTF_8).b
      Digest::SHA256.hexdigest(named << "\0".b << cleaned(text).b)
    end

    # Checks that a request to your webhook came from us, and returns what it says (a
    # WebhookEvent).
    #
    # secret: the webhook's secret (whsec_…), as the console showed it. headers: the
    # request's, in a Hash whose names may be in any case (a Rack environment's
    # HTTP_WEBHOOK_ID will do too), or anything that answers `[]` with a header by its name,
    # as Rails' `request.headers` and Net::HTTP's messages do. body: the request's body
    # exactly as it arrived, before any JSON parsing: a body parsed and written out again is
    # not the body that was signed. Its bytes are what count, whatever encoding the String
    # says it has. tolerance: how far the delivery's timestamp may be from now, in seconds.
    # now: the present time, in seconds since 1970 (for tests; the default is the clock).
    #
    # Raises a DetoxifyError with the code "invalid_webhook" if the signature is not ours,
    # the delivery is older than the tolerance (someone sending an old one again), or the
    # body is not an event. Answer those with a 400, and anything this returns with a 2xx.
    def verify_webhook(secret, headers, body, tolerance: DEFAULT_WEBHOOK_TOLERANCE, now: nil)
      unless secret.is_a?(String) && !secret.empty?
        raise configuration_error("verify_webhook needs the webhook's secret (whsec_…).")
      end
      raise TypeError, "verify_webhook takes the body as it arrived, as a String." unless body.is_a?(String)

      id, timestamp, signature = WEBHOOK_HEADERS.map { |name| webhook_header(headers, name) }
      if id.nil? || timestamp.nil? || signature.nil?
        raise invalid_webhook("a webhook-id, webhook-timestamp or webhook-signature header is missing")
      end
      raise invalid_webhook("its timestamp is not a whole number") unless timestamp.match?(/\A[0-9]+\z/)

      now = Time.now.to_i if now.nil?
      raise invalid_webhook("its timestamp is too far from now") if (now - timestamp.to_i).abs > tolerance

      # The body's bytes as they are: joined as bytes, so no encoding is read into them.
      check_signature(secret, [id, ".", timestamp, ".", body].map(&:b).join, signature)
      read_event(body) or raise invalid_webhook("its body is not an event")
    end

    private

    # A text as the API cleans it before it measures, scores or names it: no whitespace at
    # either end, and each run of whitespace inside as one space.
    def cleaned(text)
      # Each run is one space by now, so there is at most one to take from either end.
      text.encode(Encoding::UTF_8).gsub(WHITESPACE_RUN, " ").delete_prefix(" ").delete_suffix(" ")
    end

    def invalid_webhook(message)
      DetoxifyError.new("This is not a genuine webhook delivery: #{message}.", code: "invalid_webhook", status: nil)
    end

    # One header's value, however the framework at hand holds the headers; nil without one.
    def webhook_header(headers, name)
      value =
        if headers.is_a?(Hash)
          headers.find { |given, _value| header_name(given) == name }&.last
        elsif headers.respond_to?(:[])
          headers[name]
        end
      # A header sent twice is a list in some servers: the first is the one that counts.
      value = value.first if value.is_a?(Array)
      value.is_a?(String) ? value : nil
    end

    # A header's name as a Hash may hold it: "Webhook-Id", :webhook_id, or Rack's
    # "HTTP_WEBHOOK_ID".
    def header_name(given)
      given.to_s.downcase.tr("_", "-").delete_prefix("http-")
    end

    def check_signature(secret, signed, signature)
      expected = "v1=#{OpenSSL::HMAC.hexdigest('SHA256', secret.encode(Encoding::UTF_8).b, signed)}"
      genuine = false
      versioned = false
      # Every entry is compared, and each in constant time, so the time taken says nothing of
      # which entry matched or where one differed.
      signature.b.split(/ /).each do |entry|
        next unless entry.start_with?("v1=")

        versioned = true
        genuine = true if OpenSSL.secure_compare(entry, expected)
      end

      raise invalid_webhook("its signature header has no v1 signature") unless versioned
      raise invalid_webhook("its signature does not match") unless genuine
    end

    def read_event(body)
      data = JSON.parse(body.dup.force_encoding(Encoding::UTF_8))
      names = %w[id type created environment result_id]
      return nil unless data.is_a?(Hash) && names.all? { |name| data[name].is_a?(String) }

      WebhookEvent.new(
        **names.to_h { |name| [name.to_sym, data[name].freeze] },
        result: Store.read_result(data["result"]),
        error: read_failure(data["error"])
      )
    rescue JSON::ParserError, EncodingError
      nil
    end
  end
end
