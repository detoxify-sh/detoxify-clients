# frozen_string_literal: true

# Client for the Detoxify API: toxicity scores for any text, from one call.
require_relative "detoxify_sh/version"
require_relative "detoxify_sh/errors"
require_relative "detoxify_sh/lru_cache"
require_relative "detoxify_sh/segments"
require_relative "detoxify_sh/store"
require_relative "detoxify_sh/redis_store"
require_relative "detoxify_sh/sql_store"
require_relative "detoxify_sh/client"
require_relative "detoxify_sh/webhooks"
