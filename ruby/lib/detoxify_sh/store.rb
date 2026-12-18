# frozen_string_literal: true

require "digest"
require "json"

module DetoxifySh
  # What a result is kept as outside this process: Redis, a database table, anything that can
  # keep a string under a key for a while. A store is any object with
  #
  #   get(key)                     # the String kept under key, or nil
  #   set(key, value, ttl_seconds) # keeps value under key for that many seconds
  #
  # Give one as a client's `cache:` and every process that shares it shares the results.
  # RedisStore and SqlStore make one from a connection you already have.
  #
  # A store never fails a call: a `get` that raises or is slow is a miss, and a `set` that
  # raises or is slow is dropped (see the client's cache_timeout and on_cache_error).
  module Store
    KEY_PREFIX = "detoxify:v1:"
    # The prefix of a key for a request that names a model.
    MODEL_KEY_PREFIX = "detoxify:v3:"
    # The model whose answer always has its six scores.
    ORIGINAL_MODEL = "original"
    # The six "original" always answers with; `sexual_explicit` is another model's.
    ORIGINAL_FIELDS = %i[toxicity severe_toxicity obscene threat insult identity_attack].freeze
    private_constant :ORIGINAL_MODEL, :ORIGINAL_FIELDS
    # How long a client asks a store to keep a result: six hours.
    DEFAULT_TTL_SECONDS = 6 * 60 * 60
    # How long a client waits for one get or one set, in seconds.
    DEFAULT_TIMEOUT = 0.25

    module_function

    # Whether `value` can be a client's `cache:` as a store.
    def store?(value)
      value.respond_to?(:get) && value.respond_to?(:set)
    end

    # The key a result is kept under: a hash of the address and the text, never the text
    # itself, so a store holds nothing a person wrote. The same in every Detoxify client, so
    # clients in different languages share one store.
    #
    # With no model named the key is what it was before there were models to name, so results
    # kept then are still found. A named model has a prefix and a hash of its own.
    def key(base_url, text, model = nil)
      address = base_url.to_s.sub(%r{/+\z}, "")
      hashed = "#{address}\n".b
      hashed << model.encode(Encoding::UTF_8).b << "\n".b if model
      (model ? MODEL_KEY_PREFIX : KEY_PREFIX) + Digest::SHA256.hexdigest(hashed << text.encode(Encoding::UTF_8).b)
    end

    # A result as a store keeps it: the API's own JSON, and nothing else. The scores are the
    # ones the result has, in the API's order.
    def encode(result)
      scores = SCORE_FIELDS.to_h { |field| [field, result.scores.public_send(field)] }.compact
      JSON.generate({ model: result.model, scores: scores })
    end

    # What a store answered, as a result; nil for anything that is not one.
    def decode(value)
      return nil unless value.is_a?(String)

      read_result(JSON.parse(value.dup.force_encoding(Encoding::UTF_8)))
    rescue JSON::ParserError, EncodingError
      nil
    end

    # The API's answer to analyze, checked; nil when it is not one. The default model must
    # have its six scores. Any other must have `toxicity`. Either has whichever of the rest
    # it sent as numbers.
    def read_result(data)
      return nil unless data.is_a?(Hash) && data["model"].is_a?(String) && data["scores"].is_a?(Hash)

      values = SCORE_FIELDS.to_h { |field| [field, data["scores"][field.to_s]] }.select { |_, value| value.is_a?(Numeric) }
      return nil unless values.key?(:toxicity)
      return nil if data["model"] == ORIGINAL_MODEL && !ORIGINAL_FIELDS.all? { |field| values.key?(field) }

      # The model's name is frozen too, so a cached result cannot be changed by whoever reads it.
      AnalyzeResult.new(model: data["model"].freeze, scores: Scores.new(**values.transform_values(&:to_f)))
    end

    # A lifetime an adapter was given in place of the client's: nil, or whole seconds.
    def checked_ttl(ttl_seconds)
      return ttl_seconds if ttl_seconds.nil? || (ttl_seconds.is_a?(Integer) && ttl_seconds >= 1)

      raise ArgumentError, "ttl_seconds must be a whole number of seconds, 1 or more."
    end
  end
end
