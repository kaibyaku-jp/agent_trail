# frozen_string_literal: true

require "securerandom"

module AgentTrail
  # IDs in the formats the official plugins write: 32 hex characters for
  # events and traces, 16 for spans.
  module Ids
    module_function

    def event_id = SecureRandom.hex(16)

    def trace_id = SecureRandom.hex(16)

    def span_id = SecureRandom.hex(8)
  end
end
