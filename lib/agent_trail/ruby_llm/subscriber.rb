# frozen_string_literal: true

require "active_support"
require "active_support/notifications"
require "logger"

module AgentTrail
  module RubyLLM
    # Listens to RubyLLM's chat.ruby_llm events, which RubyLLM sends through
    # ActiveSupport::Notifications in Rails, and hands each finished model
    # call to the sink as agent_events rows. Checked against RubyLLM 2.2.3.
    #
    # RubyLLM sends one event per model call, when the call ends, so the
    # LLM_REQUEST row is built from the same event as the LLM_RESPONSE row.
    # The event has no time to first token, so latency_ms holds total_ms only.
    #
    # Nothing here may break the app: a failure is logged and the call is
    # dropped.
    class Subscriber
      EVENT = "chat.ruby_llm"

      def self.subscribe(sink:, config: AgentTrail.config, logger: nil)
        subscriber = new(sink: sink, config: config, logger: logger)
        ActiveSupport::Notifications.subscribe(EVENT, subscriber)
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
        return unless @config.enabled
        return if @config.sample_rate < 1 && @random.rand >= @config.sample_rate

        context = AgentTrail.current_context
        warn_missing_prompt_version unless context.key?(:prompt_version)
        rows = RowBuilder.new(config: @config, context: context).rows_for(llm_call(event))
        @sink.call(rows)
      rescue => e
        @logger.warn("agent_trail dropped an LLM call: #{e.class}: #{e.message}")
      end

      private

      def llm_call(event)
        payload = event.payload
        finished_at = Time.now
        started_at = finished_at - (event.duration / 1000.0)
        messages = Array(payload[:input_messages])
        system, others = messages.partition { |m| m.role.to_s == "system" }
        response = payload[:response]
        tokens = payload[:tokens] || response&.tokens
        run = Context.current_run

        LlmCall.new(
          model: payload[:response_model] || payload[:model],
          started_at: started_at,
          finished_at: finished_at,
          system_prompt: system.empty? ? nil : system.map { |m| text_of(m.content) }.join("\n\n"),
          messages: others.map { |m| {role: m.role, content: text_of(m.content)} },
          response_text: response && text_of(response.content),
          input_tokens: tokens&.input,
          output_tokens: tokens&.output,
          finish_reason: response.respond_to?(:finish_reason) ? response.finish_reason : nil,
          error: payload[:exception_object],
          trace_id: run&.trace_id,
          invocation_id: run&.invocation_id
        )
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
