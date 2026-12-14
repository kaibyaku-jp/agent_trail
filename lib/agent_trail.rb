# frozen_string_literal: true

require_relative "agent_trail/version"

# Records LLM events from Rails apps in the BigQuery Agent Analytics
# agent_events format. Nothing is implemented yet; see docs/concept.md.
module AgentTrail
  class Error < StandardError; end
end
