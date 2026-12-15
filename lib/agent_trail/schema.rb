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

    # The column definitions, as the plugin's _get_events_schema has them:
    # [name, type, mode] or [name, "RECORD", mode, [fields]].
    FIELDS = [
      ["timestamp", "TIMESTAMP", "REQUIRED"],
      ["event_id", "STRING", "NULLABLE"],
      ["event_type", "STRING", "NULLABLE"],
      ["agent", "STRING", "NULLABLE"],
      ["session_id", "STRING", "NULLABLE"],
      ["invocation_id", "STRING", "NULLABLE"],
      ["user_id", "STRING", "NULLABLE"],
      ["trace_id", "STRING", "NULLABLE"],
      ["span_id", "STRING", "NULLABLE"],
      ["parent_span_id", "STRING", "NULLABLE"],
      ["content", "JSON", "NULLABLE"],
      ["content_parts", "RECORD", "REPEATED", [
        ["mime_type", "STRING", "NULLABLE"],
        ["uri", "STRING", "NULLABLE"],
        ["object_ref", "RECORD", "NULLABLE", [
          ["uri", "STRING", "NULLABLE"],
          ["version", "STRING", "NULLABLE"],
          ["authorizer", "STRING", "NULLABLE"],
          ["details", "JSON", "NULLABLE"]
        ]],
        ["text", "STRING", "NULLABLE"],
        ["part_index", "INTEGER", "NULLABLE"],
        ["part_attributes", "STRING", "NULLABLE"],
        ["storage_mode", "STRING", "NULLABLE"]
      ]],
      ["attributes", "JSON", "NULLABLE"],
      ["latency_ms", "JSON", "NULLABLE"],
      ["status", "STRING", "NULLABLE"],
      ["error_message", "STRING", "NULLABLE"],
      ["is_truncated", "BOOLEAN", "NULLABLE"]
    ].freeze

    # How the plugin creates the table: daily partitions on timestamp, the
    # same clustering, and the label it reads the schema version from.
    PARTITION_FIELD = "timestamp"
    CLUSTERING_FIELDS = %w[event_type agent user_id].freeze
    LABELS = {"adk_schema_version" => VERSION}.freeze
  end
end
