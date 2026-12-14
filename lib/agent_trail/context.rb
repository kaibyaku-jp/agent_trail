# frozen_string_literal: true

module AgentTrail
  # Who and what the current LLM calls belong to. The context lives in fiber
  # storage, so threads and fibers started inside a with_context block see it
  # too, and it never leaks into the next request served by the same thread.
  module Context
    KEYS = %i[session_id user_id prompt_version].freeze
    STORAGE_KEY = :agent_trail_context
    RUN_KEY = :agent_trail_run
    EMPTY = {}.freeze

    # The IDs shared by every LLM call in the outermost with_context block:
    # the block is one invocation, and one trace.
    Run = Data.define(:trace_id, :invocation_id)

    module_function

    def current
      Fiber[STORAGE_KEY] || EMPTY
    end

    def current_run
      Fiber[RUN_KEY]
    end

    def with(**values)
      unknown = values.keys - KEYS
      unless unknown.empty?
        raise ArgumentError, "unknown context key: #{unknown.join(", ")} (known keys: #{KEYS.join(", ")})"
      end

      outer = Fiber[STORAGE_KEY]
      outer_run = Fiber[RUN_KEY]
      begin
        Fiber[STORAGE_KEY] = (outer || EMPTY).merge(values).freeze
        Fiber[RUN_KEY] = outer_run || Run.new(trace_id: Ids.trace_id, invocation_id: "e-#{SecureRandom.uuid}")
        yield
      ensure
        Fiber[STORAGE_KEY] = outer
        Fiber[RUN_KEY] = outer_run
      end
    end
  end
end
