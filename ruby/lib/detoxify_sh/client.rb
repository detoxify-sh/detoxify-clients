# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "time"
require "uri"

module DetoxifySh
  DEFAULT_BASE_URL = "https://api.detoxify.sh"

  SCORE_FIELDS = %i[toxicity severe_toxicity obscene threat insult identity_attack].freeze

  # Probabilities from 0 to 1 that the text is each of these.
  Scores = Data.define(*SCORE_FIELDS)

  # The model that produced the scores, and the scores.
  AnalyzeResult = Data.define(:model, :scores)

  # The Detoxify API.
  #
  #   detoxify = DetoxifySh::Client.new # reads DETOXIFY_API_KEY
  #   result = detoxify.analyze("You are a wonderful person")
  #   result.scores.toxicity
  #
  # Calls that may succeed when repeated (rate limits, a busy or briefly unavailable service,
  # network failures) are retried, waiting as the API asks or backing off. A call the API
  # served but whose answer was lost on the way back is charged again when retried.
  #
  # Results are kept in memory, so analyzing the same text again neither calls the API nor is
  # charged: by default 1000 of them, each for six hours. Errors are never kept.
  #
  # A text longer than one request takes (MAX_TEXT_LENGTH) is sent as several, one after
  # another: see `analyze` and `analyze_segments`.
  class Client
    # Codes that may succeed if the same call is made again.
    RETRIED_CODES = %w[
      rate_limited overloaded auth_unavailable metering_unavailable analysis_failed analysis_timeout
    ].freeze

    # The longest wait a Retry-After can ask for; a longer one is waited this long.
    MAX_RETRY_AFTER_SECONDS = 60

    # Network failures: the API could not be reached, or did not answer in time.
    NETWORK_FAILURES = [
      SystemCallError, IOError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError,
      Net::HTTPBadResponse, Net::ProtocolError
    ].freeze

    private_constant :RETRIED_CODES, :MAX_RETRY_AFTER_SECONDS, :NETWORK_FAILURES

    attr_reader :base_url, :timeout, :max_retries, :split_long_texts

    # api_key: defaults to DETOXIFY_API_KEY; nil calls without a key, with the small
    # anonymous allowance. timeout: seconds, per attempt. cache: true for the defaults, a Hash
    # of max_size and max_age (seconds, or nil for no limit) to change them, or false or nil to
    # keep no results. split_long_texts: sends a text longer than MAX_TEXT_LENGTH as several
    # requests, cut between sentences where it can be, each charged as one; with false a long
    # text is sent whole and the API refuses it (InvalidRequestError). sleep: how to wait
    # before a retry (for tests; it is given seconds).
    def initialize(api_key: :from_environment, base_url: DEFAULT_BASE_URL, timeout: 30,
                   max_retries: 2, cache: true, split_long_texts: true,
                   sleep: ->(seconds) { Kernel.sleep(seconds) })
      api_key = ENV.fetch("DETOXIFY_API_KEY", nil) if api_key == :from_environment
      @api_key = api_key.nil? || api_key.empty? ? nil : api_key
      @base_url = base_url.sub(%r{/+\z}, "")
      @timeout = timeout
      @max_retries = max_retries
      @split_long_texts = split_long_texts ? true : false
      @sleep = sleep
      @cache = make_cache(cache)
    end

    def inspect
      "#<#{self.class.name} base_url=#{@base_url.inspect}>"
    end

    # Scores one piece of text. Raises DetoxifyError (or one of its subclasses).
    #
    # A text too long for one request is sent in segments (see split_long_texts), and each
    # score is the highest among them: a text is as toxic as its worst part. Use
    # analyze_segments for each segment's own scores.
    def analyze(text)
      results = analyze_segments(text)
      return results.first if results.size == 1

      # Results are immutable, so the highest scores go in a new one, not in a cached one.
      highest = SCORE_FIELDS.to_h { |field| [field, results.map { |result| result.scores.public_send(field) }.max] }
      AnalyzeResult.new(model: results.first.model, scores: Scores.new(**highest))
    end

    # Scores a text segment by segment: one result for each segment it was sent in, in order.
    # Always an Array, of one result when the text fits in one request (or split_long_texts is
    # off). Segments are sent one after another; the first error is raised and nothing more
    # is sent.
    def analyze_segments(text)
      raise TypeError, "analyze takes the text to analyze, as a String." unless text.is_a?(String)

      segments = @split_long_texts ? DetoxifySh.segments_of(text) : [text]
      segments.map { |segment| analyze_one(segment) }
    end

    private

    # One request's worth of text: from the cache, or from the API with retries.
    def analyze_one(text)
      cached = @cache&.get(text)
      return cached if cached

      body = JSON.generate({ text: text.encode(Encoding::UTF_8) })
      retry_number = 0

      loop do
        outcome = attempt(body)
        if outcome.is_a?(AnalyzeResult)
          @cache&.set(text, outcome)
          return outcome
        end

        error, retried = outcome
        raise error if !retried || retry_number >= @max_retries

        @sleep.call(delay(error, retry_number))
        retry_number += 1
      end
    end

    def make_cache(cache)
      case cache
      when true then LRUCache.new
      when false, nil then nil
      when Hash then LRUCache.new(**cache)
      else raise ArgumentError, "cache must be true, false, nil or a Hash of max_size and max_age."
      end
    end

    def attempt(body)
      uri = URI("#{@base_url}/v1/analyze")
      request = Net::HTTP::Post.new(uri, headers)
      request.body = body
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                                                     open_timeout: @timeout, read_timeout: @timeout,
                                                     write_timeout: @timeout) do |http|
        http.request(request)
      end
      interpret(response.code.to_i, response["retry-after"], response.body.to_s)
    rescue *NETWORK_FAILURES => e
      timed_out = e.is_a?(Timeout::Error)
      message = timed_out ? "The API did not answer within #{@timeout} s." : "The API could not be reached."
      [NetworkError.new(message, code: nil, status: nil), true]
    end

    def headers
      result = {
        "accept" => "application/json",
        "content-type" => "application/json",
        "user-agent" => "detoxify-sh-ruby/#{VERSION} (ruby/#{RUBY_VERSION})"
      }
      result["authorization"] = "Bearer #{@api_key}" if @api_key
      result
    end

    def delay(error, retry_number)
      return [error.retry_after, MAX_RETRY_AFTER_SECONDS].min.to_f unless error.retry_after.nil?

      0.5 * (2**retry_number) * (0.5 + rand)
    end

    # What one response means: the result, or the error and whether to retry it.
    def interpret(status, retry_after_header, text)
      retry_after = parse_retry_after(retry_after_header)
      data = parse_json(text)

      if status == 200
        result = read_result(data)
        return result || [unexpected(status, retry_after), false]
      end

      error = data.is_a?(Hash) ? data["error"] : nil
      unless error.is_a?(Hash) && error["code"].is_a?(String) && error["message"].is_a?(String)
        return [unexpected(status, retry_after), status.between?(502, 504)]
      end

      code = error["code"]
      details = error["details"]
      help_url = error["help_url"]
      [
        DetoxifySh.error_class_for(code).new(
          error["message"],
          code: code,
          status: status,
          details: details.is_a?(Array) ? read_details(details) : nil,
          help_url: help_url.is_a?(String) ? help_url : nil,
          retry_after: retry_after
        ),
        RETRIED_CODES.include?(code)
      ]
    end

    def read_details(details)
      details.grep(Hash).map do |detail|
        ErrorDetail.new(path: detail["path"].to_s, message: detail["message"].to_s)
      end
    end

    def read_result(data)
      return nil unless data.is_a?(Hash) && data["model"].is_a?(String) && data["scores"].is_a?(Hash)

      values = SCORE_FIELDS.to_h { |field| [field, data["scores"][field.to_s]] }
      return nil unless values.values.all?(Numeric)

      # The model's name is frozen too, so a cached result cannot be changed by whoever reads it.
      AnalyzeResult.new(model: data["model"].freeze, scores: Scores.new(**values.transform_values(&:to_f)))
    end

    def parse_json(text)
      JSON.parse(text.dup.force_encoding(Encoding::UTF_8))
    rescue JSON::ParserError, EncodingError
      nil
    end

    def unexpected(status, retry_after)
      DetoxifyError.new("The API answered with an unexpected response (HTTP #{status}).",
                        code: "unexpected_response", status: status, retry_after: retry_after)
    end

    # Retry-After in seconds, from either form it may take (seconds, or an HTTP date).
    def parse_retry_after(value)
      return nil if value.nil? || value.strip.empty?
      return value.strip.to_i if value.strip.match?(/\A\d+\z/)

      [(Time.httpdate(value) - Time.now).ceil, 0].max
    rescue ArgumentError
      nil
    end
  end
end
