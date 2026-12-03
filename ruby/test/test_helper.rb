# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "detoxify_sh"
require "json"
require "minitest/autorun"

CONFORMANCE = File.expand_path("../../conformance", __dir__)
CASES = JSON.parse(File.read(File.join(CONFORMANCE, "cases.json"), encoding: "UTF-8"))

# The shared conformance server (Node), started once, or the one DETOXIFY_CONFORMANCE_URL names.
SERVER_URL = ENV.fetch("DETOXIFY_CONFORMANCE_URL") do
  reader = IO.popen(["node", File.join(CONFORMANCE, "server.mjs")])
  # Not at_exit: Minitest runs the tests from its own at_exit, and the newest runs first.
  Minitest.after_run do
    Process.kill("TERM", reader.pid)
    reader.close
  end
  reader.gets.strip
end
