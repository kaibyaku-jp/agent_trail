# frozen_string_literal: true

require "json"
require "logger"

module AgentTrail
  module Anthropic
    # Turns the spans of the anthropic gem's own OpenTelemetry tracing into
    # agent_events rows. The gem makes one span per API call, with the model,
    # token counts, stop reason and, for a stream, the time to its first
    # chunk; with content_mode: :content, also the system prompt and the
    # messages. Its tool runner adds a span around the whole loop and one per
    # tool run. This processor reads them as they end:
    #
    # - anthropic.messages.create (gen_ai.operation.name "chat"):
    #   LLM_REQUEST and LLM_RESPONSE, or LLM_ERROR.
    # - anthropic.custom_tool_use and anthropic.mcp_tool_use
    #   ("execute_tool"): TOOL_STARTING and TOOL_COMPLETED, or TOOL_ERROR.
    # - anthropic.messages.tool_runner ("invoke_agent"): AGENT_STARTING and
    #   AGENT_COMPLETED, or AGENT_ERROR.
    #
    # Who and what a call belongs to is taken when its span starts: a stream
    # is often read after the with_context block that made it has ended, or
    # inside another user's block. Inside with_context the rows take the
    # block's trace and invocation, as RubyLLM's do, even when the gem's span
    # started a trace of its own. A span started under another of the gem's
    # spans (a call in the tool runner's loop, or one a tool makes) stays
    # under it. Spans of other libraries are ignored, and nothing here may
    # break the app: a failure is logged and the span is dropped.
    class SpanProcessor
      SCOPE = "com.anthropic.sdk.ruby"
      SUCCESS = 0 # OpenTelemetry::SDK::Trace::Export::SUCCESS

      # Taken when one of the gem's spans starts. root is the outermost
      # with_context block, to be told it recorded a call.
      Start = Data.define(:trace_id, :span_id, :parent_span_id, :invocation_id, :context, :root, :sampled)

      # sink: what takes the rows; nil, the default, is the writer that
      # AgentTrail.start started, so a processor made before it still
      # records. config: nil, the default, is AgentTrail.config.
      def initialize(sink: nil, config: nil, logger: nil)
        @sink = sink
        @config = config
        @logger = logger
        # Spans are held weakly: one that never ends, such as a stream the
        # app never read, is forgotten with the span.
        @starts = ObjectSpace::WeakKeyMap.new
        @mutex = Mutex.new
        @warned = {}
      end

      attr_writer :logger

      def on_start(span, parent_context)
        return unless ours?(span)

        start = start_of(span, parent_context)
        @mutex.synchronize { @starts[span] = start }
        # The block learns now that it has a call, so it writes its
        # INVOCATION_* rows even if the call ends after it.
        start.root&.record! if start.sampled && recording?
      rescue => e
        warn_dropped(span, e)
      end

      def on_finish(span)
        return unless ours?(span)

        start = @mutex.synchronize { @starts.delete(span) } || start_of(span, nil)
        return unless start.sampled && recording?

        attributes = span.attributes || {}
        rows = case attributes["gen_ai.operation.name"]
        when "chat" then call_rows(span, attributes, start)
        when "execute_tool" then tool_rows(span, attributes, start)
        when "invoke_agent" then agent_rows(span, attributes, start)
        end
        (@sink || AgentTrail.writer).call(rows) if rows
      rescue => e
        warn_dropped(span, e)
      end

      def force_flush(timeout: nil) = SUCCESS

      def shutdown(timeout: nil) = SUCCESS

      private

      # The gem's Bedrock, Vertex, Foundry and other clients name their
      # scope after it, such as com.anthropic.sdk.ruby.bedrock.
      def ours?(span)
        name = span.instrumentation_scope&.name
        name == SCOPE || name&.start_with?("#{SCOPE}.")
      end

      def recording?
        config.enabled && !(@sink || AgentTrail.writer).nil?
      end

      def start_of(span, parent_context)
        parent = parent_start(parent_context)
        run = Context.current_run unless parent
        trace_id = parent&.trace_id || run&.trace_id || span.context.hex_trace_id
        Start.new(
          trace_id: trace_id,
          span_id: span.context.hex_span_id,
          parent_span_id: parent ? parent.span_id : (run && Context.parent_span_id(run)),
          invocation_id: parent ? parent.invocation_id : run&.invocation_id,
          context: parent ? parent.context : AgentTrail.current_context,
          root: parent ? parent.root : Context.current_root,
          sampled: parent ? parent.sampled : Sampling.trace_sampled?(config, trace_id)
        )
      end

      # The Start of the gem's span that is current where this one started.
      def parent_start(parent_context)
        return unless parent_context

        parent = ::OpenTelemetry::Trace.current_span(parent_context)
        @mutex.synchronize { @starts[parent] }
      end

      def ids(start)
        {trace_id: start.trace_id, span_id: start.span_id, parent_span_id: start.parent_span_id,
         invocation_id: start.invocation_id}
      end

      def call_rows(span, attributes, start)
        call = LlmCall.new(
          model: attributes["gen_ai.response.model"] || attributes["gen_ai.request.model"],
          started_at: time(span.start_timestamp),
          finished_at: time(span.end_timestamp),
          time_to_first_token_ms: milliseconds(attributes["gen_ai.response.time_to_first_chunk"]),
          input_tokens: attributes["gen_ai.usage.input_tokens"],
          output_tokens: attributes["gen_ai.usage.output_tokens"],
          cached_tokens: attributes["gen_ai.usage.cache_read.input_tokens"],
          thinking_tokens: attributes["gen_ai.usage.reasoning.output_tokens"],
          finish_reason: attributes["anthropic.message.stop_reason"],
          llm_config: {
            "temperature" => attributes["gen_ai.request.temperature"],
            "max_output_tokens" => attributes["gen_ai.request.max_tokens"]
          }.compact,
          request_id: attributes["anthropic.request.id"],
          retries: attributes["http.request.resend_count"],
          error: error_of(span, attributes),
          truncated: attributes["anthropic.content.truncated"] == true,
          **ids(start)
        )
        add_text(call, attributes) if config.capture_content
        RowBuilder.new(config: config, context: start.context).rows_for(call)
      end

      def tool_rows(span, attributes, start)
        tool = ToolCall.new(
          name: attributes["gen_ai.tool.name"],
          origin: span.name.start_with?("anthropic.mcp_tool_use") ? "MCP" : "LOCAL",
          started_at: time(span.start_timestamp),
          finished_at: time(span.end_timestamp),
          truncated: attributes["anthropic.content.truncated"] == true,
          **ids(start)
        )
        if config.capture_content
          tool.args = parsed(attributes["gen_ai.tool.call.arguments"], tool)
          tool.result = parsed(attributes["anthropic.tool_result.content"], tool)
        end
        # A tool's failure is its result; it is the message when kept.
        tool.error = error_of(span, attributes, message: tool.result)
        tool.result = nil if tool.error
        RowBuilder.new(config: config, context: start.context).tool_rows(tool)
      end

      def agent_rows(span, attributes, start)
        agent = AgentRun.new(
          model: attributes["gen_ai.request.model"],
          started_at: time(span.start_timestamp), finished_at: time(span.end_timestamp),
          error: error_of(span, attributes), **ids(start)
        )
        RowBuilder.new(config: config, context: start.context).agent_rows(agent)
      end

      # The gem puts the text on its spans only with content_mode: :content,
      # in the GenAI semantic conventions' message format.
      def add_text(call, attributes)
        keys = %w[gen_ai.system_instructions gen_ai.input.messages gen_ai.output.messages]
        return warn_once(:content, NO_CONTENT) if keys.none? { |key| attributes.key?(key) }

        input = messages_of(parsed(attributes["gen_ai.input.messages"], call))
        if config.content_history == :full
          system = parsed(attributes["gen_ai.system_instructions"], call)
          call.system_prompt = parts_text(system) unless system.nil?
        else
          last_answer = input.rindex { |m| m[:role] == "assistant" }
          input = input.drop(last_answer ? last_answer + 1 : 0)
        end
        call.messages = input
        output = parsed(attributes["gen_ai.output.messages"], call)
        text = messages_of(output).filter_map { |m| m[:content] unless m[:content].empty? }
        call.response_text = text.join("\n") unless text.empty?
      end

      # Messages as role and text. A value that is no longer JSON, cut by
      # an attribute length limit of the app's OpenTelemetry, is kept as it
      # is, as the text of a message without a role.
      def messages_of(value)
        return [] if value.nil?
        return [{role: "", content: value}] if value.is_a?(String)

        Array(value).select { |m| m.is_a?(Hash) }.map { |m| {role: m["role"].to_s, content: parts_text(m["parts"])} }
      end

      # Text parts as they are; tool calls, tool results and other parts as
      # their JSON. Reasoning is left out, as it is from replies. A text part
      # holds its text in content; a block of a tool result, in the Messages
      # API's own format, in text.
      def parts_text(parts)
        return parts if parts.is_a?(String)

        Array(parts).filter_map do |part|
          next JSON.generate(part) unless part.is_a?(Hash)
          next if part["type"] == "reasoning"

          (part["type"] == "text") ? (part["content"] || part["text"]).to_s : JSON.generate(part)
        end.join("\n")
      end

      # The type the gem records, such as "overloaded_error" or
      # "tool_error"; message is the tool's result, which the gem keeps only
      # in content mode.
      def error_of(span, attributes, message: nil)
        return unless span.status&.code == ::OpenTelemetry::Trace::Status::ERROR

        message = parts_text(message) unless message.nil? || message.is_a?(String)
        ErrorType.new(name: attributes["error.type"] || "error", message: message)
      end

      # The JSON the gem wrote, parsed; a value that does not parse marks the
      # row truncated and is kept as text.
      def parsed(value, call)
        return value unless value.is_a?(String)

        JSON.parse(value)
      rescue JSON::ParserError
        call.truncated = true
        warn_once(:cut, CUT_CONTENT)
        value
      end

      def time(nanoseconds)
        Time.at(0, nanoseconds, :nsec) if nanoseconds
      end

      def milliseconds(seconds)
        (seconds * 1000).round if seconds.is_a?(Numeric)
      end

      NO_CONTENT = "agent_trail: capture_content is on, but the Anthropic client records no text; create it " \
        "with open_telemetry: {traces: {content_mode: :content}}"
      CUT_CONTENT = "agent_trail: the Anthropic client's span content was cut short, probably by an OpenTelemetry " \
        "attribute length limit; the rows keep it as text, marked is_truncated"
      private_constant :NO_CONTENT, :CUT_CONTENT

      def warn_once(key, message)
        return if @warned[key]

        @warned[key] = true
        logger.warn(message)
        nil
      end

      # The class only: a message from redact or the sink may quote the text.
      def warn_dropped(span, error)
        logger.warn("agent_trail dropped an Anthropic span #{span&.name}: #{error.class}")
      end

      def config = @config || AgentTrail.config

      def logger
        @logger ||= Logger.new($stderr, progname: "agent_trail")
      end
    end
  end
end
