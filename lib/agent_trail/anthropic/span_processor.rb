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
    #   AGENT_COMPLETED, or AGENT_ERROR. The calls and tool runs of the loop
    #   are children of its span.
    #
    # Inside with_context the rows take the block's trace and invocation, as
    # RubyLLM's do, so a call is under the invocation span even when the
    # gem's span started a trace of its own. Spans of other libraries are
    # ignored, and nothing here may break the app: a failure is logged and
    # the span is dropped.
    class SpanProcessor
      SCOPE = "com.anthropic.sdk.ruby"
      INVALID_SPAN_ID = ("\0" * 8).b.freeze
      SUCCESS = 0 # OpenTelemetry::SDK::Trace::Export::SUCCESS

      # sink: what takes the rows; nil, the default, is the writer that
      # AgentTrail.start started, so a processor made before it still
      # records. config: nil, the default, is AgentTrail.config.
      def initialize(sink: nil, config: nil, logger: nil)
        @sink = sink
        @config = config
        @logger = logger
        @runners = {}
        @mutex = Mutex.new
        @warned_content = false
      end

      # Notes each tool runner as it starts, so the calls of its loop,
      # which end first, are put under it.
      def on_start(span, _parent_context)
        return unless ours?(span) && span.attributes&.[]("gen_ai.operation.name") == "invoke_agent"

        @mutex.synchronize { @runners[span.context.hex_span_id] = span.attributes["gen_ai.agent.name"] }
      rescue => e
        warn_dropped(span, e)
      end

      def on_finish(span)
        return unless ours?(span)

        attributes = span.attributes || {}
        operation = attributes["gen_ai.operation.name"]
        runner = @mutex.synchronize { @runners.delete(span.context.hex_span_id) } if operation == "invoke_agent"
        return unless config.enabled

        sink = @sink || AgentTrail.writer
        return unless sink

        ids = ids_for(span)
        return unless Sampling.trace_sampled?(config, ids[:trace_id])

        rows = case operation
        when "chat" then call_rows(span, attributes, ids)
        when "execute_tool" then tool_rows(span, attributes, ids)
        when "invoke_agent" then agent_rows(span, attributes, ids, runner)
        end
        return unless rows

        sink.call(rows)
        Context.record!
      rescue => e
        warn_dropped(span, e)
      end

      attr_writer :logger

      def force_flush(timeout: nil) = SUCCESS

      def shutdown(timeout: nil) = SUCCESS

      private

      def ours?(span)
        span.instrumentation_scope&.name == SCOPE
      end

      # The block's trace and invocation inside with_context; else the
      # span's own trace. A span under a tool runner stays under it; any
      # other goes under the running agent or the invocation, as a RubyLLM
      # call does.
      def ids_for(span)
        run = Context.current_run
        parent = span.parent_span_id
        parent = (parent.nil? || parent == INVALID_SPAN_ID) ? nil : parent.unpack1("H*")
        runner = parent && @mutex.synchronize { @runners.key?(parent) }
        {
          trace_id: run&.trace_id || span.context.hex_trace_id,
          span_id: span.context.hex_span_id,
          parent_span_id: (runner || run.nil?) ? parent : Context.parent_span_id(run),
          invocation_id: run&.invocation_id,
          agent: (@mutex.synchronize { @runners[parent] } if runner)
        }
      end

      def call_rows(span, attributes, ids)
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
          error: error_of(span, attributes),
          **ids
        )
        add_text(call, attributes) if config.capture_content
        RowBuilder.new(config: config, context: AgentTrail.current_context).rows_for(call)
      end

      def tool_rows(span, attributes, ids)
        tool = ToolCall.new(
          name: attributes["gen_ai.tool.name"],
          origin: span.name.start_with?("anthropic.mcp_tool_use") ? "MCP" : "LOCAL",
          args: json(attributes["gen_ai.tool.call.arguments"]),
          result: json(attributes["anthropic.tool_result.content"]),
          error: error_of(span, attributes),
          started_at: time(span.start_timestamp),
          finished_at: time(span.end_timestamp),
          **ids
        )
        RowBuilder.new(config: config, context: AgentTrail.current_context).tool_rows(tool)
      end

      def agent_rows(span, attributes, ids, name)
        agent = AgentRun.new(
          name: name, model: attributes["gen_ai.request.model"],
          started_at: time(span.start_timestamp), finished_at: time(span.end_timestamp),
          error: error_of(span, attributes),
          trace_id: ids[:trace_id], span_id: ids[:span_id], parent_span_id: ids[:parent_span_id],
          invocation_id: ids[:invocation_id]
        )
        RowBuilder.new(config: config, context: AgentTrail.current_context).agent_rows(agent)
      end

      # The gem puts the text on its spans only with content_mode: :content,
      # in the GenAI semantic conventions' message format.
      def add_text(call, attributes)
        system = json(attributes["gen_ai.system_instructions"])
        input = json(attributes["gen_ai.input.messages"])
        output = json(attributes["gen_ai.output.messages"])
        return warn_no_content if [system, input, output].all?(&:nil?)

        messages = Array(input).select { |m| m.is_a?(Hash) }.map { |m| {role: m["role"].to_s, content: parts_text(m["parts"])} }
        if config.content_history == :full
          call.system_prompt = parts_text(system) if system
        else
          last_answer = messages.rindex { |m| m[:role] == "assistant" }
          messages = messages.drop(last_answer ? last_answer + 1 : 0)
        end
        call.messages = messages
        text = Array(output).select { |m| m.is_a?(Hash) }.flat_map { |m| Array(m["parts"]) }
          .select { |p| p.is_a?(Hash) && p["type"] == "text" }.map { |p| p["content"] }
        call.response_text = text.join("\n") unless text.empty?
      end

      # Text parts as they are; tool calls, tool results and other parts as
      # their JSON.
      def parts_text(parts)
        Array(parts).map do |part|
          (part.is_a?(Hash) && part["type"] == "text") ? part["content"].to_s : JSON.generate(part)
        end.join("\n")
      end

      # Only the type the gem records, such as "overloaded_error" or
      # "tool_error": its spans hold no error message.
      def error_of(span, attributes)
        return unless span.status&.code == ::OpenTelemetry::Trace::Status::ERROR

        ErrorType.new(attributes["error.type"] || "error")
      end

      def json(value)
        return if value.nil?
        return value unless value.is_a?(String)

        JSON.parse(value)
      rescue JSON::ParserError
        value
      end

      def time(nanoseconds)
        Time.at(0, nanoseconds, :nsec) if nanoseconds
      end

      def milliseconds(seconds)
        (seconds * 1000).round if seconds.is_a?(Numeric)
      end

      def warn_no_content
        return if @warned_content
        @warned_content = true
        logger.warn("agent_trail: capture_content is on, but the Anthropic client records no text; create it " \
          "with open_telemetry: {traces: {content_mode: :content}}")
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
