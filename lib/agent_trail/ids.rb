# frozen_string_literal: true

require "securerandom"

module AgentTrail
  # IDs in the formats the official plugins write: 32 hex characters for
  # events and traces, 16 for spans.
  module Ids
    module_function

    def event_id = SecureRandom.hex(16)

    # The trace ID of the current OpenTelemetry span when there is one, as
    # the official plugin takes it, so rows join to the app's traces in Cloud
    # Trace or any other tracing backend; otherwise a new one.
    def trace_id = opentelemetry_trace_id || SecureRandom.hex(16)

    def span_id = SecureRandom.hex(8)

    # nil when the app does not load OpenTelemetry or no span is current.
    def opentelemetry_trace_id
      return unless defined?(::OpenTelemetry::Trace)

      context = ::OpenTelemetry::Trace.current_span.context
      context.hex_trace_id if context.valid?
    rescue
      nil
    end
  end
end
