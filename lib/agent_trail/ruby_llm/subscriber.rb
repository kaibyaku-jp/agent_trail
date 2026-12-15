# frozen_string_literal: true

require "active_support"
require "active_support/notifications"
require "logger"

module AgentTrail
  module RubyLLM
    # Listens to RubyLLM's events, which RubyLLM sends through
    # ActiveSupport::Notifications in Rails, and hands agent_events rows to
    # the sink. Checked against RubyLLM 2.2.3.
    #
    # - chat.ruby_llm, one per model call: LLM_REQUEST and LLM_RESPONSE (or
    #   LLM_ERROR). The event comes when the call ends, so both rows are
    #   built from it. It has no time to first token: that is timed only
    #   for replies streamed through AgentTrail.stream (see FirstChunk).
    # - tool_call.ruby_llm, one per tool call: TOOL_STARTING and
    #   TOOL_COMPLETED (or TOOL_ERROR).
    # - agent.ruby_llm, around each run of a RubyLLM::Agent: AGENT_STARTING
    #   and AGENT_COMPLETED (or AGENT_ERROR). The calls the agent makes are
    #   children of its span. Its start is needed for that, so this event
    #   goes to a StartListener, which ActiveSupport::Notifications calls
    #   at start and at finish. It also hears chat.ruby_llm start, to time
    #   the first streamed chunk (see FirstChunk).
    # - invocation.agent_trail, from Context when an outermost with_context
    #   block that recorded a call ends: INVOCATION_STARTING and
    #   INVOCATION_COMPLETED (or INVOCATION_ERROR). Its span is the parent
    #   of the calls' spans, as in the ADK plugin.
    #
    # Nothing here may break the app: a failure is logged and the call is
    # dropped.
    class Subscriber
      EVENT = "chat.ruby_llm"
      TOOL_EVENT = "tool_call.ruby_llm"
      AGENT_EVENT = "agent.ruby_llm"
      START_EVENTS = /\A(?:agent\.ruby_llm|chat\.ruby_llm)\z/
      EVENTS = /\A(?:chat\.ruby_llm|tool_call\.ruby_llm|invocation\.agent_trail)\z/

      # Returns the subscriptions, for ActiveSupport::Notifications.unsubscribe.
      def self.subscribe(sink:, config: AgentTrail.config, logger: nil)
        subscriber = new(sink: sink, config: config, logger: logger)
        [
          ActiveSupport::Notifications.subscribe(EVENTS, subscriber),
          ActiveSupport::Notifications.subscribe(START_EVENTS, subscriber.start_listener)
        ]
      end

      # Hears agent.ruby_llm at its start and finish, and chat.ruby_llm at
      # its start.
      class StartListener
        def initialize(subscriber)
          @subscriber = subscriber
        end

        def start(name, _id, payload)
          (name == AGENT_EVENT) ? @subscriber.agent_started(payload) : FirstChunk.start
        end

        def finish(name, _id, payload)
          @subscriber.agent_finished(payload) if name == AGENT_EVENT
        end
      end

      def initialize(sink:, config: AgentTrail.config, logger: nil, random: Random)
        @sink = sink
        @config = config
        @logger = logger || Logger.new($stderr, progname: "agent_trail")
        @random = random
        @warned_prompt_version = false
      end

      # ActiveSupport::Notifications calls this with one argument, the event.
      def call(event)
        # Taken even when not recording, so a clock never outlives its call.
        first_chunk_ms = FirstChunk.take if event.name == EVENT
        return unless @config.enabled

        case event.name
        when EVENT then record_call(event, first_chunk_ms)
        when TOOL_EVENT then record_tool(event)
        when Context::INVOCATION_EVENT then record_invocation(event)
        end
      rescue => e
        # The class only: a message from redact or the sink may quote the text.
        @logger.warn("agent_trail dropped a #{event.name} event: #{e.class}")
      end

      def start_listener = StartListener.new(self)

      def agent_started(payload) # :nodoc:
        Context.start_agent(payload[:agent_name], payload) if @config.enabled
      rescue => e
        @logger.warn("agent_trail dropped an #{AGENT_EVENT} event: #{e.class}")
      end

      # Closes the agent's span even when recording is off or fails, so the
      # calls that follow are not put under it.
      def agent_finished(payload) # :nodoc:
        span = Context.finish_agent(payload)
        return unless span && @config.enabled && sampled?(span.run)

        chat = payload[:chat]
        agent = AgentRun.new(
          name: span.name, description: payload[:agent_description], model: model_of(chat),
          instruction: (instruction_of(chat) if @config.capture_content), sub_agents: sub_agents_of(chat),
          started_at: span.started_at, finished_at: Time.now, error: payload[:exception_object],
          trace_id: span.run.trace_id, span_id: span.span_id, parent_span_id: span.parent_span_id,
          invocation_id: span.run.invocation_id
        )
        @sink.call(RowBuilder.new(config: @config, context: AgentTrail.current_context).agent_rows(agent))
        Context.record!
      rescue => e
        @logger.warn("agent_trail dropped an #{AGENT_EVENT} event: #{e.class}")
      end

      private

      def model_of(chat)
        model = chat.model if chat.respond_to?(:model)
        model.respond_to?(:id) ? model.id : model
      end

      def instruction_of(chat)
        return unless chat.respond_to?(:messages)

        system = Array(chat.messages).select { |m| m.respond_to?(:role) && m.role.to_s == "system" }
        system.empty? ? nil : system.map { |m| text_of(m.content) }.join("\n\n")
      end

      # The tools that are agents, by the names the model calls them.
      def sub_agents_of(chat)
        tools = chat.tools if chat.respond_to?(:tools)
        return [] unless tools.is_a?(Hash)

        tools.select { |_name, tool| tool_origin(tool) == "SUB_AGENT" }.keys.map(&:to_s)
      rescue
        [] # Chat#tools raises when two tools share a name
      end

      def record_call(event, first_chunk_ms = nil)
        run = Context.current_run
        return unless sampled?(run)

        context = AgentTrail.current_context
        warn_missing_prompt_version unless context.key?(:prompt_version)
        call = llm_call(event, run)
        call.time_to_first_token_ms = first_chunk_ms
        rows = RowBuilder.new(config: @config, context: context).rows_for(call)
        @sink.call(rows)
        Context.record!
      end

      def record_tool(event)
        run = Context.current_run
        return unless sampled?(run)

        payload = event.payload
        finished_at = Time.now
        result = payload[:result]
        error = payload[:exception_object] || returned_error(result)
        tool = ToolCall.new(
          name: payload[:tool_name], origin: tool_origin(payload[:tool]),
          args: payload[:tool_arguments], result: error ? nil : result, error: error,
          started_at: finished_at - (event.duration / 1000.0), finished_at: finished_at,
          trace_id: run&.trace_id, parent_span_id: Context.parent_span_id(run), invocation_id: run&.invocation_id,
          agent: payload[:agent_name]
        )
        @sink.call(RowBuilder.new(config: @config, context: AgentTrail.current_context).tool_rows(tool))
        Context.record!
      end

      def record_invocation(event)
        invocation = event.payload[:invocation]
        return unless sampled?(invocation)

        @sink.call(RowBuilder.new(config: @config, context: event.payload[:context]).invocation_rows(invocation))
      end

      # RubyLLM hands a tool's rescued failure, or an unknown tool, back to
      # the model as {error: ...}; the ADK plugin records such results as
      # TOOL_ERROR.
      def returned_error(result)
        return unless result.is_a?(Hash)

        result[:error] || result["error"]
      end

      # By class name, so RubyLLM need not be loaded.
      def tool_origin(tool)
        names = tool.class.ancestors.map(&:name)
        if names.include?("RubyLLM::MCP::Tool") then "MCP"
        elsif names.include?("RubyLLM::AgentTool") then "SUB_AGENT"
        else "LOCAL"
        end
      end

      # Keeps or drops whole conversations: inside with_context the choice
      # follows the trace_id, so every call of a trace gets the same answer.
      # A call outside any block is a trace of its own and is drawn at random.
      # It reads the trace ID's last 8 hex digits: an ID taken from an
      # OpenTelemetry span may begin with a timestamp, as AWS X-Ray's do,
      # but ends in random digits.
      def sampled?(run)
        rate = @config.sample_rate
        return true if rate >= 1
        return false if rate <= 0
        return @random.rand < rate unless run

        run.trace_id[-8, 8].to_i(16) < (rate * 0x1_0000_0000)
      end

      def llm_call(event, run)
        payload = event.payload
        finished_at = Time.now
        started_at = finished_at - (event.duration / 1000.0)
        response = payload[:response]
        tokens = payload[:tokens] || response&.tokens
        call = LlmCall.new(
          model: payload[:response_model] || payload[:model],
          started_at: started_at,
          finished_at: finished_at,
          input_tokens: prompt_tokens(tokens),
          output_tokens: tokens&.output,
          cached_tokens: token_count(tokens, :cache_read),
          thinking_tokens: token_count(tokens, :thinking),
          tools: Array(payload[:tools]).map(&:to_s),
          llm_config: {"temperature" => payload[:temperature], "max_output_tokens" => payload[:max_output_tokens]}.compact,
          finish_reason: response.respond_to?(:finish_reason) ? response.finish_reason : nil,
          error: payload[:exception_object],
          trace_id: run&.trace_id,
          parent_span_id: Context.parent_span_id(run),
          invocation_id: run&.invocation_id,
          agent: payload[:agent_name]
        )
        add_text(call, Array(payload[:input_messages]), response) if @config.capture_content
        call
      end

      # RubyLLM's input counts only uncached tokens; the ADK plugin's
      # prompt_token_count, and so context_cache_hit_rate in its views,
      # counts the whole prompt.
      def prompt_tokens(tokens)
        input = token_count(tokens, :input)
        return unless input

        input + token_count(tokens, :cache_read).to_i + token_count(tokens, :cache_write).to_i
      end

      def token_count(tokens, name)
        tokens.public_send(name) if tokens.respond_to?(name)
      end

      # Only runs with capture_content on: the text is not read otherwise.
      def add_text(call, messages, response)
        if @config.content_history == :full
          system, others = messages.partition { |m| m.role.to_s == "system" }
          call.system_prompt = system.map { |m| text_of(m.content) }.join("\n\n") unless system.empty?
        else
          last_answer = messages.rindex { |m| m.role.to_s == "assistant" }
          others = messages.drop(last_answer ? last_answer + 1 : 0).reject { |m| m.role.to_s == "system" }
        end
        call.messages = others.map { |m| {role: m.role, content: text_of(m.content)} }
        call.response_text = response && text_of(response.content)
      end

      def text_of(content)
        case content
        when nil, String then content
        else content.respond_to?(:text) ? content.text : content.to_s
        end
      end

      def warn_missing_prompt_version
        return if @warned_prompt_version
        @warned_prompt_version = true
        @logger.warn("agent_trail: no prompt_version in the context; pass it to AgentTrail.with_context " \
          "so calls can be compared by prompt version")
      end
    end
  end
end
