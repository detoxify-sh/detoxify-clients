# frozen_string_literal: true

require_relative "lib/detoxify_sh/version"

Gem::Specification.new do |spec|
  spec.name = "detoxify-sh"
  spec.version = DetoxifySh::VERSION
  spec.summary = "Client for the Detoxify API: toxicity scores for any text, from one call."
  spec.description = "Scores text for toxicity, severe toxicity, obscenity, threats, insults " \
                     "and identity attacks through the Detoxify API. No dependencies."
  spec.authors = ["Detoxify"]
  spec.homepage = "https://detoxify.sh"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.2"
  spec.metadata = {
    "documentation_uri" => "https://detoxify.sh/docs/",
    "rubygems_mfa_required" => "true"
  }
  spec.files = Dir["lib/**/*.rb", "sig/**/*.rbs", "README.md"]
  spec.require_paths = ["lib"]
end
