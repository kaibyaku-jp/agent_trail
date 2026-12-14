# frozen_string_literal: true

module AgentTrail
  # The agent_events table of the BigQuery Agent Analytics plugin for ADK.
  # SCHEMA_VERSION follows the plugin's own (_SCHEMA_VERSION = "2", the
  # version that added event_id), so a row from this gem and a row from the
  # official plugins read the same.
  module Schema
    VERSION = "2"

    COLUMNS = %w[
      timestamp event_id event_type agent session_id invocation_id user_id
      trace_id span_id parent_span_id content attributes latency_ms status
      error_message is_truncated content_parts
    ].freeze

    # The JSON columns. Rows hold them as Ruby hashes (or nil); the writer
    # serializes them.
    JSON_COLUMNS = %w[content attributes latency_ms].freeze

    # The plugin's default max_content_length, counted in characters.
    MAX_CONTENT_LENGTH = 500 * 1024
    TRUNCATION_MARK = "...[TRUNCATED]"
  end
end
