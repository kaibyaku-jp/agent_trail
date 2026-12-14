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

    def with(**values, &)
      unknown = values.keys - KEYS
      unless unknown.empty?
        raise ArgumentError, "unknown context key: #{unknown.join(", ")} (known keys: #{KEYS.join(", ")})"
      end

      enter(values, Fiber[RUN_KEY] || new_run, &)
    end

    # The current context and run as plain strings, for carrying them across
    # a process boundary such as a job queue. nil outside any block.
    def dump
      run = current_run
      return unless run

      current.transform_keys(&:to_s).transform_values { |v| v&.to_s }
        .merge("trace_id" => run.trace_id, "invocation_id" => run.invocation_id)
    end

    # Runs the block inside a context that dump produced, so its LLM calls
    # join the same trace and invocation. Keys it does not know, say from a
    # newer version, are skipped; a payload without IDs just runs the block.
    def restore(payload, &)
      trace_id = payload["trace_id"] if payload.is_a?(Hash)
      invocation_id = payload["invocation_id"] if payload.is_a?(Hash)
      return yield unless trace_id.is_a?(String) && invocation_id.is_a?(String)

      values = KEYS.filter_map { |key| [key, payload[key.to_s]] if payload.key?(key.to_s) }.to_h
      enter(values, Run.new(trace_id: trace_id, invocation_id: invocation_id), &)
    end

    def enter(values, run)
      outer = Fiber[STORAGE_KEY]
      outer_run = Fiber[RUN_KEY]
      begin
        Fiber[STORAGE_KEY] = (outer || EMPTY).merge(values).freeze
        Fiber[RUN_KEY] = run
        yield
      ensure
        Fiber[STORAGE_KEY] = outer
        Fiber[RUN_KEY] = outer_run
      end
    end
    private_class_method :enter

    def new_run
      Run.new(trace_id: Ids.trace_id, invocation_id: "e-#{SecureRandom.uuid}")
    end
    private_class_method :new_run
  end
end
