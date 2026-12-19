# frozen_string_literal: true

# Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.
# DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client.
# With DETOXIFY_EXAMPLE_ENVIRONMENT set, the text is submitted to be scored later (which needs
# a paid plan) and the result waited for, in place of a call that waits.
require "detoxify_sh"
require "json"

base_url = ENV.fetch("DETOXIFY_BASE_URL", "")
detoxify = DetoxifySh::Client.new(base_url: base_url.empty? ? DetoxifySh::DEFAULT_BASE_URL : base_url)
text = ENV.fetch("DETOXIFY_TEXT", "hello")
environment = ENV.fetch("DETOXIFY_EXAMPLE_ENVIRONMENT", "")

begin
  if environment.empty?
    result = detoxify.analyze(text)
    puts JSON.generate({ ok: true, model: result.model, scores: result.scores.to_h })
  else
    id = detoxify.submit(text, environment: environment).id
    found = detoxify.wait_for_result(id)
    if found.completed?
      puts JSON.generate({ ok: true, id: id, model: found.result.model, scores: found.result.scores.to_h })
    else
      puts JSON.generate({ ok: false, id: id, class: "DetoxifyError", code: found.error.code, status: nil })
    end
  end
rescue DetoxifySh::DetoxifyError => e
  puts JSON.generate({ ok: false, class: e.class.name.split("::").last, code: e.code, status: e.status })
end
