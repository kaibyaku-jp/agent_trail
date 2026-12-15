# frozen_string_literal: true

require_relative "lib/agent_trail/version"

Gem::Specification.new do |spec|
  spec.name = "agent_trail"
  spec.version = AgentTrail::VERSION
  spec.authors = ["KAIBYAKU K.K"]
  spec.summary = "Rails logger that writes LLM events compatible with the BigQuery Agent Analytics schema."
  spec.homepage = "https://github.com/kaibyaku-jp/agent_trail"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3"

  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["changelog_uri"] = "#{spec.homepage}/blob/main/CHANGELOG.md"
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.files = Dir.glob(["lib/**/*.rb", "lib/**/*.rake", "README.md", "LICENSE", "CHANGELOG.md"], base: __dir__)

  spec.add_dependency "activesupport", ">= 7.1"
  spec.add_dependency "google-cloud-bigquery", "~> 1.50"
end
