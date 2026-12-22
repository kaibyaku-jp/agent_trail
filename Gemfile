# frozen_string_literal: true

source "https://rubygems.org"

gemspec

# gemfiles/*.gemfile set @rails to test an older Rails.
rails = @rails || ">= 7.1"
gem "activesupport", rails
gem "activejob", rails
gem "railties", rails
gem "irb"
gem "rake"
gem "rspec", "~> 3.12"
gem "standard", "~> 1.50"

# The integration specs run the real RubyLLM against a local fake server.
gem "ruby_llm", "~> 2.2"
gem "webrick"

# The Anthropic specs run the real anthropic gem against a local fake server.
gem "anthropic", "~> 2.23"

# Ids reads the current OpenTelemetry span when the app loads OpenTelemetry.
gem "opentelemetry-sdk", "~> 1.5"

# The OpenAI specs run the real openai gem against a local fake server.
gem "openai", "~> 1.14"
