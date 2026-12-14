# frozen_string_literal: true

module AgentTrail
  # Who and what the current LLM calls belong to. The context lives in fiber
  # storage, so threads and fibers started inside a with_context block see it
  # too, and it never leaks into the next request served by the same thread.
  module Context
    KEYS = %i[session_id user_id prompt_version].freeze
    STORAGE_KEY = :agent_trail_context
    EMPTY = {}.freeze

    module_function

    def current
      Fiber[STORAGE_KEY] || EMPTY
    end

    def with(**values)
      unknown = values.keys - KEYS
      unless unknown.empty?
        raise ArgumentError, "unknown context key: #{unknown.join(", ")} (known keys: #{KEYS.join(", ")})"
      end

      outer = Fiber[STORAGE_KEY]
      begin
        Fiber[STORAGE_KEY] = (outer || EMPTY).merge(values).freeze
        yield
      ensure
        Fiber[STORAGE_KEY] = outer
      end
    end
  end
end
