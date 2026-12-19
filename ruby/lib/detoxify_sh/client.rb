# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "time"
require "uri"

module DetoxifySh
  DEFAULT_BASE_URL = "https://api.detoxify.sh"

  SCORE_FIELDS = %i[toxicity severe_toxicity obscene threat insult identity_attack sexual_explicit].freeze

  # Probabilities from 0 to 1 that the text is each of these. `toxicity` is always there. The
  # others are the ones the model's answer had: the default model ("original") answers with
  # the first six, "unbiased" with all seven, and another may answer with `toxicity` alone. A
  # score the answer did not have is nil, and `to_h` leaves it out.
  Scores = Data.define(*SCORE_FIELDS) do
    def initialize(toxicity:, severe_toxicity: nil, obscene: nil, threat: nil, insult: nil, identity_attack: nil,
                   sexual_explicit: nil)
      super
    end

    # Only the scores the model returned, so that what is printed or compared is what there is.
    def to_h(&)
      # The block is kept from super, which would otherwise be given it before the absent
      # scores are left out.
      present = super(&nil).compact
      block_given? ? present.to_h(&) : present
    end
  end

  # The model that produced the scores, and the scores.
  AnalyzeResult = Data.define(:model, :scores)

  # A publishable key, as `create_publishable_key` returns it. `id` is what its usage is listed
  # under and is not a credential; `key` (dtxp_…) is what you send to the browser or device;
  # `expires_at` is when it stops working, ISO 8601, as the API wrote it. The rest are the
  # locks it was given, nil where it has none.
  PublishableKey = Data.define(:id, :key, :expires_at, :allowed_origins, :device_key, :max_units, :label)

  # What `submit` answers with: where the result will be. `id` is the result's id: what
  # `get_result` takes, and what a webhook's delivery names. `status` is always "pending":
  # the text has been taken, not scored. `environment` is the one the call named.
  Submission = Data.define(:id, :status, :environment)

  # Why an asynchronous call could not be scored: one of the API's error codes, and its
  # meaning. It is a value in a result or a webhook's event, never raised.
  Failure = Data.define(:code, :message)

  # The result of an asynchronous call, as `get_result` finds it: not scored yet, scored, or
  # failed. Tell them apart by `status` ("pending", "completed" or "failed") or by the
  # predicates. `result` is what `analyze` would have answered (an AnalyzeResult), on a
  # completed one and nil otherwise; `error` says why (a Failure), on a failed one and nil
  # otherwise.
  AsyncResult = Data.define(:id, :status, :result, :error) do
    def initialize(id:, status:, result: nil, error: nil)
      super
    end

    def pending? = status == "pending"
    def completed? = status == "completed"
    def failed? = status == "failed"

    # Only what the result has, so that what is printed or compared is what there is.
    def to_h(&)
      present = super(&nil).compact
      block_given? ? present.to_h(&) : present
    end
  end

  # How long `wait_for_result` waits for a result unless told otherwise, in seconds.
  DEFAULT_WAIT_TIMEOUT = 60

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
  # charged: by default 1000 of them, each for six hours. Errors are never kept. Given a store
  # (see Store) as `cache:`, results are kept there and shared by every process that uses it.
  #
  # A text longer than one request takes (MAX_TEXT_LENGTH, or the model's own limit in
  # MAX_TEXT_LENGTHS) is sent as several, one after another: see `analyze` and
  # `analyze_segments`.
  #
  # An API key must never be in a browser or an app. There, your server mints a short-lived
  # publishable key (`create_publishable_key`) and the app calls the API with that. A Ruby
  # program in that position (a desktop or command-line tool you hand to other people) uses
  # client mode, which a client given a publishable key is in without being told:
  #
  #   detoxify = DetoxifySh::Client.new(publishable_key: -> { fetch_key_from_my_server })
  class Client
    MODES = %i[server client].freeze
    API_KEY_PREFIX = "dtx_"
    PUBLISHABLE_KEY_PREFIX = "dtxp_"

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

    # The waits between `wait_for_result`'s asks: half a second, doubling, never over five.
    FIRST_WAIT_SECONDS = 0.5
    LONGEST_WAIT_SECONDS = 5

    # One request to the API: what is sent, and the status that is its answer.
    Request = Data.define(:verb, :path, :body, :ok) do
      def initialize(path:, verb: "POST", body: nil, ok: 200)
        super
      end
    end

    private_constant :RETRIED_CODES, :MAX_RETRY_AFTER_SECONDS, :NETWORK_FAILURES,
                     :API_KEY_PREFIX, :PUBLISHABLE_KEY_PREFIX, :FIRST_WAIT_SECONDS,
                     :LONGEST_WAIT_SECONDS, :Request

    attr_reader :mode, :base_url, :timeout, :max_retries, :split_long_texts
    # The model calls are scored with unless they name one; nil for the API's default.
    attr_reader :model

    # mode: :server on your server, with your API key; :client in a program that runs where an
    # API key must never be, with a publishable key your server minted. Left out (nil), it is
    # :client when a publishable key is given and :server otherwise; given, it always wins. In
    # client mode DETOXIFY_API_KEY is never read, an API key is refused wherever it is given,
    # and the client cannot mint. publishable_key (client mode): the key (dtxp_…), or anything
    # that responds to `call` and returns one, which also lets the client replace an expired
    # key by itself; with neither, calls are anonymous. A setup the client refuses raises a
    # DetoxifyError with the code "invalid_configuration", before anything is sent.
    #
    # api_key (server mode): defaults to DETOXIFY_API_KEY; nil calls without a key, with the small
    # anonymous allowance. timeout: seconds, per attempt. cache: true for the defaults, a Hash
    # of max_size and max_age (seconds, or nil for no limit) to change them, or false or nil to
    # keep no results; or a store (see Store, RedisStore, SqlStore), which then holds the results
    # in place of memory. cache_timeout: seconds one read or write of a store may take (nil
    # for no limit of the client's own). on_cache_error: called with the error and :get or
    # :set when a store fails or is too slow; the call it was part of goes on regardless.
    # split_long_texts: sends a text longer than the model takes (MAX_TEXT_LENGTHS) as several
    # requests, cut between sentences where it can be, each charged as one; with false a long
    # text is sent whole and the API refuses it (InvalidRequestError). model: the model to
    # score with, for every call that does not name one itself: "textdetox", say, which reads
    # many languages, returns only `toxicity`, needs a paid plan and costs more units; nil
    # (the default) names none, which is the API's default model ("original"). sleep: how to
    # wait before a retry (for tests; it is given seconds).
    def initialize(api_key: :from_environment, base_url: DEFAULT_BASE_URL, timeout: 30,
                   max_retries: 2, cache: true, split_long_texts: true,
                   sleep: ->(seconds) { Kernel.sleep(seconds) }, mode: nil, publishable_key: nil,
                   cache_timeout: Store::DEFAULT_TIMEOUT, on_cache_error: nil, model: nil)
      # A publishable key, or a way to fetch one, says where the client runs.
      mode = publishable_key.nil? || publishable_key == "" ? :server : :client if mode.nil?
      @mode = mode.respond_to?(:to_sym) ? mode.to_sym : mode
      raise DetoxifySh.configuration_error("mode must be :server or :client.") unless MODES.include?(@mode)

      @key_mutex = Mutex.new
      @mode == :client ? configure_client(api_key, publishable_key) : configure_server(api_key, publishable_key)
      @model = checked_model(model)
      @base_url = base_url.sub(%r{/+\z}, "")
      @timeout = timeout
      @max_retries = max_retries
      @split_long_texts = split_long_texts ? true : false
      @sleep = sleep
      @store = Store.store?(cache) ? cache : nil
      @cache = @store ? nil : make_cache(cache)
      unless cache_timeout.nil? || (cache_timeout.is_a?(Numeric) && cache_timeout.positive?)
        raise ArgumentError, "cache_timeout must be more than 0, or nil."
      end

      @cache_timeout = cache_timeout
      @on_cache_error = on_cache_error
      @store_lock = Mutex.new
      @store_late = []
    end

    def inspect
      "#<#{self.class.name} mode=#{@mode.inspect} base_url=#{@base_url.inspect}>"
    end

    # Server mode. Mints a publishable key for a browser or device to call the API with, so
    # your API key never leaves your server. Send its `key` to the client. Its calls count
    # against your account exactly as your own do. Minting is free.
    #
    # expires_in: seconds until the key expires, 60 to 86400 (the API's default is 3600).
    # allowed_origins: origins the key may be used from, such as "https://app.example.com" or
    # "https://*.example.com"; browsers enforce this, but a program can send any origin, so
    # also keep the key short-lived or capped. device_key: locks the key to one device, by the
    # thumbprint of the device key the app made. max_units: the most units the key may use in
    # its life. label: your own name for whoever the key is for, shown beside its usage; no
    # personal data. Only what is given is sent.
    def create_publishable_key(expires_in: nil, allowed_origins: nil, device_key: nil, max_units: nil, label: nil)
      unless @mode == :server
        raise DetoxifySh.configuration_error(
          "A client in client mode cannot mint publishable keys: do it on your server."
        )
      end
      raise DetoxifySh.configuration_error("Minting a publishable key needs your API key.") unless @api_key

      body = {
        expires_in: expires_in, allowed_origins: allowed_origins, device_key: device_key,
        max_units: max_units, label: label
      }.compact
      request = Request.new(path: "/v1/publishable-keys", body: JSON.generate(body))
      perform(request) { |data| read_publishable_key(data) }
    end

    # Server mode. Hands a text over to be scored later, and returns at once with the id its
    # result will have (a Submission). When it is scored, the webhooks of `environment` are
    # each sent the result (check a delivery with DetoxifySh.verify_webhook); `get_result`
    # and `wait_for_result` fetch it by the id. Needs a paid plan. Costs what `analyze`
    # costs, once it is scored.
    #
    # environment: one of your account's environments ("production", say): the webhooks you
    # gave that environment in the console are the ones sent the result. model: the model to
    # score this text with, in place of the client's.
    #
    # The text is sent whole: one longer than the model takes is refused by the API
    # (InvalidRequestError). Use `submit_large` for those. Nothing is read from or kept in
    # the cache.
    def submit(text, environment:, model: nil)
      model = submitting(text, environment, model)
      submit_one(text, environment, model)
    end

    # `submit` for a text of any length: a text longer than the model takes is sent in
    # segments, cut as `analyze` cuts it (whatever split_long_texts says), and each segment
    # is a submission of its own, with its own id and its own delivery. One Submission for
    # each segment, in order; always an Array.
    #
    # Segments are sent one after another. The first error is raised and nothing more is
    # sent, but the segments already taken stay taken: they are scored, charged and
    # delivered.
    def submit_large(text, environment:, model: nil)
      model = submitting(text, environment, model)
      DetoxifySh.segments_of(text, DetoxifySh.max_text_length_of(model)).map do |segment|
        submit_one(segment, environment, model)
      end
    end

    # Server mode. The result of an asynchronous call (an AsyncResult), by the id `submit`
    # answered with: pending, completed with the scores, or failed with why. A failed result
    # is returned, not raised. An id that is not yours, or is no longer kept (three days
    # after your last call for it), raises a DetoxifyError with the code "not_found". Free.
    def get_result(id)
      server_only("fetch a result")
      raise TypeError, "get_result takes the result's id, as a String." unless id.is_a?(String)
      raise ArgumentError, "get_result takes the result's id, which cannot be empty." if id.empty?

      request = Request.new(verb: "GET", path: "/v1/results/#{path_segment(id)}")
      perform(request) { |data| read_async_result(data) }
    end

    # Server mode. Asks for a result until it is no longer pending, and returns it: completed
    # or failed. It asks at once, then after half a second, then after twice as long each
    # time up to five seconds. If the waits would add up to more than `timeout` (seconds), it
    # raises a DetoxifyError with the code "wait_timeout": the result may still come, so ask
    # again later or rely on your webhook.
    def wait_for_result(id, timeout: DEFAULT_WAIT_TIMEOUT)
      unless timeout.is_a?(Numeric) && !timeout.negative?
        raise ArgumentError, "timeout must be a number of seconds, 0 or more."
      end

      waited = 0
      wait = FIRST_WAIT_SECONDS
      loop do
        result = get_result(id)
        return result unless result.pending?

        if waited + wait > timeout
          raise DetoxifyError.new(
            "The result was still pending after #{format('%g', waited)} seconds of waiting.",
            code: "wait_timeout", status: nil
          )
        end

        @sleep.call(wait)
        waited += wait
        wait = [wait * 2, LONGEST_WAIT_SECONDS].min
      end
    end

    # Scores one piece of text. Raises DetoxifyError (or one of its subclasses).
    #
    # A text too long for one request is sent in segments (see split_long_texts), and each
    # score is the highest among them: a text is as toxic as its worst part. Use
    # analyze_segments for each segment's own scores.
    #
    # model: the model to score this text with, in place of the client's.
    def analyze(text, model: nil)
      results = analyze_segments(text, model: model)
      return results.first if results.size == 1

      # Results are immutable, so the highest scores go in a new one, not in a cached one.
      # Only the scores the first segment has: one the model does not return stays absent.
      highest = results.first.scores.to_h do |field, _score|
        [field, results.filter_map { |result| result.scores.public_send(field) }.max]
      end
      AnalyzeResult.new(model: results.first.model, scores: Scores.new(**highest))
    end

    # Scores a text segment by segment: one result for each segment it was sent in, in order.
    # Always an Array, of one result when the text fits in one request (or split_long_texts is
    # off). Segments are sent one after another; the first error is raised and nothing more
    # is sent.
    #
    # model: the model to score this text with, in place of the client's.
    def analyze_segments(text, model: nil)
      raise TypeError, "analyze takes the text to analyze, as a String." unless text.is_a?(String)

      model = checked_model(model) || @model
      segments = @split_long_texts ? DetoxifySh.segments_of(text, DetoxifySh.max_text_length_of(model)) : [text]
      segments.map { |segment| analyze_one(segment, model) }
    end

    private

    # What `submit` and `submit_large` check before sending anything; the model in force.
    def submitting(text, environment, model)
      server_only("make an asynchronous call")
      raise TypeError, "submit takes the text to analyze, as a String." unless text.is_a?(String)
      unless environment.is_a?(String)
        raise TypeError, 'submit takes the environment whose webhooks get the result: environment: "production".'
      end
      raise ArgumentError, "submit takes the environment whose webhooks get the result, which cannot be empty." if environment.empty?

      checked_model(model) || @model
    end

    def submit_one(text, environment, model)
      body = { text: text.encode(Encoding::UTF_8) }
      body[:model] = model.encode(Encoding::UTF_8) if model
      body[:environment] = environment.encode(Encoding::UTF_8)
      # Taken, to be answered later. Scores at once (a 200) are not what was asked for.
      request = Request.new(path: "/v1/analyze", body: JSON.generate(body), ok: 202)
      perform(request) { |data| read_submission(data) }
    end

    # Asynchronous calls and their results are a server's: the API refuses a publishable key
    # for them, so a client in client mode says so before sending anything.
    def server_only(what)
      return if @mode == :server

      raise DetoxifySh.configuration_error(
        "A client in client mode cannot #{what}: do it on your server, with your API key."
      )
    end

    # An id as one segment of a path, whatever it holds: every byte but letters, digits and
    # `-._~` percent-encoded, so no id can name another path.
    def path_segment(id)
      id.encode(Encoding::UTF_8).b.gsub(/[^A-Za-z0-9\-._~]/n) { |byte| format("%%%02X", byte.ord) }
    end

    def configure_server(api_key, publishable_key)
      api_key = ENV.fetch("DETOXIFY_API_KEY", nil) if api_key == :from_environment
      @api_key = api_key.nil? || api_key.empty? ? nil : api_key
      if @api_key&.start_with?(PUBLISHABLE_KEY_PREFIX)
        raise DetoxifySh.configuration_error(
          "A publishable key is for client mode: pass it as publishable_key."
        )
      end
      unless publishable_key.nil? || publishable_key == ""
        raise DetoxifySh.configuration_error("publishable_key is for client mode, not mode: :server.")
      end

      @publishable_key = nil
      @key_source = nil
    end

    def configure_client(api_key, publishable_key)
      # The environment is not read at all: this program runs on someone else's machine, and a
      # variable set there for another purpose must not become a credential we send.
      unless api_key == :from_environment || api_key.nil? || api_key == ""
        raise DetoxifySh.configuration_error(
          "An API key must not be used in client mode: anyone using the program could read it. " \
          "Mint a publishable key on your server (create_publishable_key) and pass it as publishable_key."
        )
      end

      @api_key = nil
      @key_source = publishable_key.respond_to?(:call) ? publishable_key : nil
      @publishable_key = publishable_key.nil? || @key_source ? nil : checked_publishable_key(publishable_key)
    end

    # A publishable key as given or fetched, or the reason it cannot be one. The key itself
    # is never put in the message.
    def checked_publishable_key(key)
      unless key.is_a?(String) && !key.empty?
        raise DetoxifySh.configuration_error("The publishable key must be a String (dtxp_…).")
      end
      if key.start_with?(API_KEY_PREFIX)
        raise DetoxifySh.configuration_error(
          "That is an API key, not a publishable key. An API key must never reach a browser or device: " \
          "have your server mint a publishable key (create_publishable_key) and send that."
        )
      end

      key.dup.freeze
    end

    # A model's name as given, or nil for none; anything else is a mistake in the setup. The
    # client need not know the name: a model newer than this client is sent as it is.
    def checked_model(model)
      return nil if model.nil?
      unless model.is_a?(String) && !model.empty?
        raise DetoxifySh.configuration_error('model must be the name of a model, such as "textdetox".')
      end

      model.dup.freeze
    end

    # The key to send: the API key, or the publishable key, fetched if there is none yet.
    def credential
      return @api_key if @mode == :server
      return @publishable_key unless @key_source

      @key_mutex.synchronize { @publishable_key ||= fetch_key }
    end

    # Fetches a key to replace `stale`, unless a call in flight beside this one already has.
    def replace_key(stale)
      @key_mutex.synchronize do
        @publishable_key = nil if @publishable_key == stale
        @publishable_key ||= fetch_key
      end
    end

    # Asks the key source for a key. Always called holding the mutex, so calls in flight
    # together wait for one fetch and share its key. What the source raises is passed on, and
    # nothing is kept of a failed fetch: the next call asks again.
    def fetch_key
      checked_publishable_key(@key_source.call)
    end

    # One request's worth of text: from the cache, or from the API with retries.
    def analyze_one(text, model)
      return analyze_through_store(text, model) if @store
      return fetch_result(text, model) unless @cache

      # The model beside the text, so one model's result for a text is never another's, and
      # no text can be mistaken for a model and a text. No model named is the default model,
      # as it is to the API. The text is copied because a Hash copies only a key that is
      # itself a String, and the caller may change theirs afterwards.
      key = [model || Store::DEFAULT_MODEL, text.frozen? ? text : text.dup.freeze].freeze
      cached = @cache.get(key)
      return cached if cached

      result = fetch_result(text, model)
      @cache.set(key, result)
      result
    end

    def fetch_result(text, model)
      body = { text: text.encode(Encoding::UTF_8) }
      # No model named is no `model` sent: the request it always was.
      body[:model] = model.encode(Encoding::UTF_8) if model
      perform(Request.new(path: "/v1/analyze", body: JSON.generate(body))) { |data| read_result(data) }
    end

    def analyze_through_store(text, model)
      key = Store.key(@base_url, text, model)
      cached = Store.decode(store_call(:get) { @store.get(key) })
      return cached if cached

      result = fetch_result(text, model)
      # Waited for, up to the limit, so the result is kept by the time the caller has it.
      store_call(:set) { @store.set(key, Store.encode(result), Store::DEFAULT_TTL_SECONDS) }
      result
    end

    # One read or write of the store, which may raise or never answer. Neither may fail the
    # call it is part of: each is reported and answers nothing.
    def store_call(operation, &call)
      @cache_timeout ? within_limit(operation, call) : call.call
    rescue StandardError => e
      begin
        @on_cache_error&.call(e, operation)
      rescue StandardError
        # A hook that raises must not fail the call either.
      end
      nil
    end

    # Ruby cannot safely stop a call that is blocked in a driver: Timeout.timeout raises in
    # the middle of it and can leave the connection half-read, so that a later read gets an
    # earlier answer. So the store is called on a thread of its own, and one that is late is
    # left to finish there. Until it has, the store is not called again but skipped: a store
    # that hangs costs one wait and one thread for each caller, not for each call, and the
    # client never has two calls on a connection that the program gave only one.
    def within_limit(operation, call)
      late = @store_lock.synchronize do
        @store_late.select!(&:alive?)
        @store_late.any?
      end
      raise Timeout::Error, "The cache store's #{operation} was skipped: an earlier call has not answered." if late

      worker = Thread.new do
        Thread.current.report_on_exception = false
        call.call
      end
      return worker.value if worker.join(@cache_timeout)

      @store_lock.synchronize { @store_late << worker }
      raise Timeout::Error, "The cache store's #{operation} took longer than #{@cache_timeout} s."
    end

    # One call to the API: its attempts, the waits between them, and one change of key.
    # `read` makes the result from the JSON of the answer (the status the request names), or
    # nil if it is not the contract's shape.
    def perform(request, &read)
      retry_number = 0
      refreshed = false

      loop do
        key = credential
        outcome = attempt(request, key, read)
        return outcome unless outcome.is_a?(Array)

        error, retried = outcome
        # An expired publishable key is not a failure to wait out: get another and send the
        # request again at once. Once for each call, so a server handing out dead keys ends
        # in its error, not in a loop.
        if error.code == "publishable_key_expired" && @key_source && key && !refreshed
          refreshed = true
          replace_key(key)
          next
        end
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
      else raise ArgumentError, "cache must be true, false, nil, a Hash of max_size and max_age, or a store."
      end
    end

    # One request: the result, or the error and whether to retry it.
    def attempt(request, key, read)
      uri = URI("#{@base_url}#{request.path}")
      sending = (request.verb == "GET" ? Net::HTTP::Get : Net::HTTP::Post).new(uri, headers(key, request))
      sending.body = request.body if request.body
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                                                     open_timeout: @timeout, read_timeout: @timeout,
                                                     write_timeout: @timeout) do |http|
        http.request(sending)
      end
      interpret(response.code.to_i, response["retry-after"], response.body.to_s, read, request.ok)
    rescue *NETWORK_FAILURES => e
      timed_out = e.is_a?(Timeout::Error)
      message = timed_out ? "The API did not answer within #{@timeout} s." : "The API could not be reached."
      [NetworkError.new(message, code: nil, status: nil), true]
    end

    def headers(key, request)
      result = {
        "accept" => "application/json",
        "user-agent" => "detoxify-sh-ruby/#{VERSION} (ruby/#{RUBY_VERSION})"
      }
      # Only what has a body says what the body is.
      result["content-type"] = "application/json" if request.body
      result["authorization"] = "Bearer #{key}" if key
      result
    end

    def delay(error, retry_number)
      return [error.retry_after, MAX_RETRY_AFTER_SECONDS].min.to_f unless error.retry_after.nil?

      0.5 * (2**retry_number) * (0.5 + rand)
    end

    # What one response means: the result, or the error and whether to retry it.
    def interpret(status, retry_after_header, text, read, expected = 200)
      retry_after = parse_retry_after(retry_after_header)
      data = parse_json(text)

      # The one status that is this call's answer. Any other 2xx is not: scores in answer to
      # `submit`, or a 202 in answer to `analyze`, falls through to "unexpected" below.
      if status == expected
        result = read.call(data)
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
      Store.read_result(data)
    end

    def read_submission(data)
      return nil unless data.is_a?(Hash) && %w[id status environment].all? { |name| data[name].is_a?(String) }

      Submission.new(id: data["id"].freeze, status: data["status"].freeze, environment: data["environment"].freeze)
    end

    def read_async_result(data)
      return nil unless data.is_a?(Hash) && data["id"].is_a?(String)

      id = data["id"].freeze
      case data["status"]
      when "pending" then AsyncResult.new(id: id, status: "pending")
      when "completed"
        result = read_result(data["result"])
        result && AsyncResult.new(id: id, status: "completed", result: result)
      when "failed"
        error = DetoxifySh.read_failure(data["error"])
        error && AsyncResult.new(id: id, status: "failed", error: error)
      end
    end

    def read_publishable_key(data)
      return nil unless data.is_a?(Hash) && %w[id publishable_key expires_at].all? { |name| data[name].is_a?(String) }

      origins = data["allowed_origins"]
      PublishableKey.new(
        id: data["id"].freeze,
        key: data["publishable_key"].freeze,
        expires_at: data["expires_at"].freeze,
        allowed_origins: origins.is_a?(Array) ? origins.grep(String).each(&:freeze).freeze : nil,
        device_key: data["device_key"].is_a?(String) ? data["device_key"].freeze : nil,
        max_units: data["max_units"].is_a?(Numeric) ? data["max_units"] : nil,
        label: data["label"].is_a?(String) ? data["label"].freeze : nil
      )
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

  # Why a call failed, as a result or a webhook's event says it; nil when it does not.
  def self.read_failure(data)
    return nil unless data.is_a?(Hash) && data["code"].is_a?(String) && data["message"].is_a?(String)

    Failure.new(code: data["code"].freeze, message: data["message"].freeze)
  end
end
