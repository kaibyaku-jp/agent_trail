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
  #
  # Running agents (RubyLLM's agent.ruby_llm event) are kept the same way,
  # as AgentSpans: the calls an agent makes are children of its span. An
  # agent run outside any with_context block is a trace of its own.
  module Context
    KEYS = %i[session_id user_id prompt_version].freeze
    STORAGE_KEY = :agent_trail_context
    AGENT_KEY = :agent_trail_agent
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

    # One running agent, from the start of its event to the end. token is
    # the event's payload, which tells this run from a nested one.
    class AgentSpan
      attr_reader :name, :run, :span_id, :parent_span_id, :parent, :started_at, :token

      def initialize(name:, run:, parent_span_id:, parent:, token:)
        @name = name
        @run = run
        @span_id = Ids.span_id
        @parent_span_id = parent_span_id
        @parent = parent
        @token = token
        @started_at = Time.now
        @ended = false
      end

      def end! = (@ended = true)

      def ended? = @ended
    end

    module_function

    def current
      live_scope&.values || EMPTY
    end

    def current_run
      live_scope&.run || live_agent&.run
    end

    # The span a call made now belongs under: the running agent's, when it
    # runs in this trace, or else the invocation's.
    def parent_span_id(run = current_run)
      agent = live_agent
      return agent.span_id if agent && run && agent.run == run

      run&.span_id
    end

    # Opens an AgentSpan for an agent run that starts now and makes it the
    # current one.
    def start_agent(name, token)
      run = current_run || new_run(span_id: nil)
      span = AgentSpan.new(name: name, run: run, parent_span_id: parent_span_id(run), parent: Fiber[AGENT_KEY],
        token: token)
      Fiber[AGENT_KEY] = span
    end

    # Closes the AgentSpan that start_agent opened with this token and
    # returns it; nil when there is none in this fiber.
    def finish_agent(token)
      span = Fiber[AGENT_KEY]
      span = span.parent until span.nil? || span.token.equal?(token)
      return unless span

      span.end!
      Fiber[AGENT_KEY] = span.parent
      span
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
      rescue Exception => error # standard:disable Lint/RescueException
        # Any exception, so a block stopped by Interrupt or a job runner's
        # shutdown is recorded as an error; it is raised again unchanged.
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

    # The outermost with_context block running now; nil outside any.
    def current_root
      live_scope&.root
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
    # span_id is the span the job's calls belong under: the running agent's,
    # or the invocation's.
    def dump
      run = current_run
      return unless run

      current.transform_keys(&:to_s).transform_values { |v| v&.to_s }
        .merge("trace_id" => run.trace_id, "invocation_id" => run.invocation_id, "span_id" => parent_span_id(run))
        .compact
    end

    # Runs the block inside a context that dump produced, so its LLM calls
    # join the same trace and invocation. Anything that does not look like
    # what dump writes is ignored. Without a usable payload the block runs
    # with no context at all, never with one the thread happened to inherit,
    # and outside any agent the thread happened to inherit. A job run in
    # the block that enqueued it (perform_now, or the inline adapter) is
    # part of that block's invocation, so the calls it makes give the block
    # its INVOCATION_* rows.
    def restore(payload, &)
      run = run_from(payload)
      return isolated(nil, &) unless run

      values = KEYS.filter_map do |key|
        value = payload[key.to_s]
        [key, value] if value.is_a?(String) && value.length <= MAX_VALUE_LENGTH
      end
      outer = live_scope
      parent = outer if outer && outer.run.invocation_id == run.invocation_id
      isolated(Scope.new(values.to_h.freeze, run, parent), &)
    end

    # Forgets the agents this thread is running. An agent's span is closed
    # when its event finishes, but ActiveSupport::Notifications skips the
    # finish when another listener's start raises; the Railtie calls this
    # when each request or job is done, so such a span cannot reach the
    # next one on the same thread.
    def clear_agents
      Fiber[AGENT_KEY] = nil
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

    def live_agent
      span = Fiber[AGENT_KEY]
      span = span.parent while span&.ended?
      span
    end
    private_class_method :live_agent

    def isolated(scope, &)
      saved_agent = Fiber[AGENT_KEY]
      Fiber[AGENT_KEY] = nil
      begin
        enter(scope, &)
      ensure
        Fiber[AGENT_KEY] = saved_agent
      end
    end
    private_class_method :isolated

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

    def new_run(span_id: Ids.span_id)
      Run.new(trace_id: Ids.trace_id, invocation_id: "e-#{SecureRandom.uuid}", span_id: span_id)
    end
    private_class_method :new_run
  end
end
