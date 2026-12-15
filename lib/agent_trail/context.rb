# frozen_string_literal: true

require "active_support"
require "active_support/notifications"

module AgentTrail
  # Who and what the current LLM calls belong to.
  #
  # The context lives in fiber storage, so threads and fibers started inside
  # a with_context block see it while the block runs. Ruby copies fiber
  # storage into every new thread, so a thread can outlive the block that
  # started it: a pool's worker thread created inside a block serves other
  # users afterwards. Each block is therefore a Scope that is marked ended
  # when the block exits, and an ended scope is never read: a thread left
  # holding one falls back to the enclosing scope that is still running, or
  # to no context at all.
  module Context
    KEYS = %i[session_id user_id prompt_version].freeze
    STORAGE_KEY = :agent_trail_context
    EMPTY = {}.freeze

    # Payload IDs restored from a job must look like the ones Ids makes.
    TRACE_ID_FORMAT = /\A\h{32}\z/
    SPAN_ID_FORMAT = /\A\h{16}\z/
    INVOCATION_ID_FORMAT = /\Ae-[\w-]{1,64}\z/
    MAX_VALUE_LENGTH = 1024

    # Sent when an outermost with_context block that recorded a call ends,
    # so the subscriber can write its INVOCATION_* rows.
    INVOCATION_EVENT = "invocation.agent_trail"

    # The IDs shared by every call in the outermost with_context block: the
    # block is one invocation and one trace, and span_id is the invocation's
    # span, the parent of the calls' spans.
    Run = Data.define(:trace_id, :invocation_id, :span_id)

    # One with_context block. ended is set, once, when the block exits;
    # recorded, on the outermost block, once a call in it was recorded.
    class Scope
      attr_reader :values, :run, :parent, :started_at

      def initialize(values, run, parent)
        @values = values
        @run = run
        @parent = parent
        @started_at = Time.now
        @ended = false
        @recorded = false
      end

      def end! = (@ended = true)

      def ended? = @ended

      def root
        scope = self
        scope = scope.parent while scope.parent
        scope
      end

      def record! = (@recorded = true)

      def recorded? = @recorded
    end

    module_function

    def current
      live_scope&.values || EMPTY
    end

    def current_run
      live_scope&.run
    end

    def with(**values, &)
      unknown = values.keys - KEYS
      unless unknown.empty?
        raise ArgumentError, "unknown context key: #{unknown.join(", ")} (known keys: #{KEYS.join(", ")})"
      end

      outer = live_scope
      scope = Scope.new((outer&.values || EMPTY).merge(values).freeze, outer&.run || new_run, outer)
      return enter(scope, &) if outer

      begin
        enter(scope, &)
      rescue => error
        raise
      ensure
        finish_invocation(scope, error) if scope.recorded?
      end
    end

    # Marks the current invocation as having recorded a call, so it gets
    # INVOCATION_* rows when it ends. A job's restored context is not an
    # invocation of its own: its calls join the one that enqueued it.
    def record!
      live_scope&.root&.record!
    end

    def finish_invocation(scope, error)
      run = scope.run
      ActiveSupport::Notifications.instrument(INVOCATION_EVENT,
        invocation: Invocation.new(trace_id: run.trace_id, span_id: run.span_id, invocation_id: run.invocation_id,
          started_at: scope.started_at, finished_at: Time.now, error: error),
        context: scope.values)
    rescue
      # Runs in an ensure: an error from any subscriber must not replace the
      # block's own result or exception.
      nil
    end
    private_class_method :finish_invocation

    # The current context and run as plain strings, for carrying them across
    # a process boundary such as a job queue. nil outside any block.
    def dump
      scope = live_scope
      return unless scope

      scope.values.transform_keys(&:to_s).transform_values { |v| v&.to_s }
        .merge("trace_id" => scope.run.trace_id, "invocation_id" => scope.run.invocation_id,
          "span_id" => scope.run.span_id)
    end

    # Runs the block inside a context that dump produced, so its LLM calls
    # join the same trace and invocation. Anything that does not look like
    # what dump writes is ignored. Without a usable payload the block runs
    # with no context at all, never with one the thread happened to inherit.
    def restore(payload, &)
      run = run_from(payload)
      return enter(nil, &) unless run

      values = KEYS.filter_map do |key|
        value = payload[key.to_s]
        [key, value] if value.is_a?(String) && value.length <= MAX_VALUE_LENGTH
      end
      enter(Scope.new(values.to_h.freeze, run, nil), &)
    end

    def run_from(payload)
      return unless payload.is_a?(Hash)

      trace_id = payload["trace_id"]
      invocation_id = payload["invocation_id"]
      return unless trace_id.is_a?(String) && TRACE_ID_FORMAT.match?(trace_id)
      return unless invocation_id.is_a?(String) && INVOCATION_ID_FORMAT.match?(invocation_id)

      span_id = payload["span_id"]
      span_id = nil unless span_id.is_a?(String) && SPAN_ID_FORMAT.match?(span_id)
      Run.new(trace_id: trace_id, invocation_id: invocation_id, span_id: span_id)
    end
    private_class_method :run_from

    def live_scope
      scope = Fiber[STORAGE_KEY]
      scope = scope.parent while scope&.ended?
      scope
    end
    private_class_method :live_scope

    def enter(scope)
      saved = Fiber[STORAGE_KEY]
      begin
        Fiber[STORAGE_KEY] = scope
        yield
      ensure
        scope&.end!
        Fiber[STORAGE_KEY] = saved
      end
    end
    private_class_method :enter

    def new_run
      Run.new(trace_id: Ids.trace_id, invocation_id: "e-#{SecureRandom.uuid}", span_id: Ids.span_id)
    end
    private_class_method :new_run
  end
end
