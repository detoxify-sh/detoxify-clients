# frozen_string_literal: true

# Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.
# DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client.
require "detoxify_sh"
require "json"

base_url = ENV.fetch("DETOXIFY_BASE_URL", "")
detoxify = DetoxifySh::Client.new(base_url: base_url.empty? ? DetoxifySh::DEFAULT_BASE_URL : base_url)

begin
  result = detoxify.analyze(ENV.fetch("DETOXIFY_TEXT", "hello"))
  puts JSON.generate({ ok: true, model: result.model, scores: result.scores.to_h })
rescue DetoxifySh::DetoxifyError => e
  puts JSON.generate({ ok: false, class: e.class.name.split("::").last, code: e.code, status: e.status })
end
