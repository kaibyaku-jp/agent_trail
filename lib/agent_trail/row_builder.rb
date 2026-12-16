# frozen_string_literal: true

module AgentTrail
  # Turns one LlmCall into agent_events rows the way the ADK plugin writes a
  # model call: an LLM_REQUEST row when the call starts, then an
  # LLM_RESPONSE row, or an LLM_ERROR row when it failed. Both rows share the
  # call's span_id and parent_span_id.
  #
  # Prompt and response text are left out unless config.capture_content is
  # true; token counts and timings are always kept. Text that is kept goes
  # through config.redact and is cut at Schema::MAX_CONTENT_LENGTH.
  class RowBuilder
    def initialize(config: AgentTrail.config, context: AgentTrail.current_context)
      @config = config
      @context = context
      @truncated = false
    end

    def rows_for(call)
      span_id = call.span_id || Ids.span_id
      ids = {
        trace_id: call.trace_id || Ids.trace_id,
        span_id: span_id,
        parent_span_id: call.parent_span_id,
        invocation_id: call.invocation_id
      }
      [request_row(call, ids), call.error ? error_row(call, ids) : response_row(call, ids)]
    end

    # A tool call as TOOL_STARTING and TOOL_COMPLETED rows, or TOOL_ERROR
    # when it raised or returned an error, sharing one span. Arguments and
    # results are kept only with capture_content, like prompt text.
    def tool_rows(tool)
      ids = {
        trace_id: tool.trace_id || Ids.trace_id,
        span_id: tool.span_id || Ids.span_id,
        parent_span_id: tool.parent_span_id,
        invocation_id: tool.invocation_id
      }
      described = {"tool" => tool.name.to_s, "tool_origin" => tool.origin}
      latency = {"total_ms" => duration_ms(tool)}.compact

      @truncated = tool.truncated ? true : false
      args = described.merge(capture("args" => tool.args))
      starting = row("TOOL_STARTING", tool.started_at, ids, agent: tool.agent, content: args,
        attributes: attributes({}))

      @truncated = tool.truncated ? true : false
      finished = if tool.error
        row("TOOL_ERROR", tool.finished_at, ids, agent: tool.agent, content: described.merge(capture("args" => tool.args)),
          attributes: attributes({}), latency_ms: latency, status: "ERROR", error_message: error_message(tool.error))
      else
        row("TOOL_COMPLETED", tool.finished_at, ids, agent: tool.agent,
          content: described.merge(capture("result" => tool.result)), attributes: attributes({}), latency_ms: latency)
      end
      [starting, finished]
    end

    # An outermost with_context block as INVOCATION_STARTING and
    # INVOCATION_COMPLETED rows, or INVOCATION_ERROR when the block raised.
    # Its span is the parent of every call made in it.
    def invocation_rows(invocation)
      ids = {
        trace_id: invocation.trace_id,
        span_id: invocation.span_id,
        parent_span_id: nil,
        invocation_id: invocation.invocation_id
      }
      @truncated = false
      starting = row("INVOCATION_STARTING", invocation.started_at, ids, attributes: attributes({}))
      latency = {"total_ms" => duration_ms(invocation)}.compact
      finished = if invocation.error
        row("INVOCATION_ERROR", invocation.finished_at, ids, attributes: attributes({}), latency_ms: latency,
          status: "ERROR", error_message: error_message(invocation.error))
      else
        row("INVOCATION_COMPLETED", invocation.finished_at, ids, attributes: attributes({}), latency_ms: latency)
      end
      [starting, finished]
    end

    # An agent run as AGENT_STARTING and AGENT_COMPLETED rows, or
    # AGENT_ERROR when it raised. Its span is the parent of the calls it made.
    # The instruction is the agent's system prompt, kept only with
    # capture_content.
    def agent_rows(agent)
      ids = {
        trace_id: agent.trace_id,
        span_id: agent.span_id,
        parent_span_id: agent.parent_span_id,
        invocation_id: agent.invocation_id
      }
      @truncated = false
      instruction = text(agent.instruction) if @config.capture_content
      starting = row("AGENT_STARTING", agent.started_at, ids, agent: agent.name,
        content: instruction && {"text_summary" => instruction},
        attributes: attributes(
          "agent_description" => agent.description&.to_s,
          "model" => agent.model&.to_s,
          "sub_agents" => Array(agent.sub_agents).empty? ? nil : agent.sub_agents.map(&:to_s)
        ))

      @truncated = false
      latency = {"total_ms" => duration_ms(agent)}.compact
      finished = if agent.error
        row("AGENT_ERROR", agent.finished_at, ids, agent: agent.name, attributes: attributes({}), latency_ms: latency,
          status: "ERROR", error_message: error_message(agent.error))
      else
        row("AGENT_COMPLETED", agent.finished_at, ids, agent: agent.name, attributes: attributes({}), latency_ms: latency)
      end
      [starting, finished]
    end

    private

    # The given entries, made safe for a JSON column, when content capture
    # is on; nothing otherwise.
    def capture(entries)
      return {} unless @config.capture_content

      entries.compact.transform_values { |value| json_safe(value) }
    end

    # Strings, hash keys and numbers go through redact, strings also through
    # the length limit; other leaves become strings, so any tool argument or
    # result fits a JSON column.
    def json_safe(value, depth = 0)
      return text(value.to_s) if depth > 8

      case value
      when nil, true, false then value
      when Integer then number(value)
      when Float then value.finite? ? number(value) : text(value.to_s)
      when Hash then value.to_h { |k, v| [text(k.to_s), json_safe(v, depth + 1)] }
      when Array then value.map { |v| json_safe(v, depth + 1) }
      when String then text(value)
      else text(value.respond_to?(:content) ? value.content.to_s : value.to_s) # e.g. RubyLLM::Tool::Halt
      end
    end

    def request_row(call, ids)
      @truncated = call.truncated ? true : false
      content = if @config.capture_content
        captured = {
          "system_prompt" => text(call.system_prompt),
          "prompt" => call.messages&.map { |m| {"role" => m[:role].to_s, "content" => text(m[:content])} }
        }.compact
        captured unless captured.empty?
      end

      row(
        "LLM_REQUEST", call.started_at, ids, agent: call.agent,
        content: content,
        attributes: attributes(
          "model" => call.model,
          "tools" => (call.tools.nil? || call.tools.empty?) ? nil : call.tools.map(&:to_s),
          "llm_config" => (call.llm_config.nil? || call.llm_config.empty?) ? nil : call.llm_config
        )
      )
    end

    def response_row(call, ids)
      @truncated = call.truncated ? true : false
      usage = {"prompt" => call.input_tokens, "completion" => call.output_tokens, "total" => total_tokens(call)}.compact
      content = {}
      content["response"] = text(call.response_text) if @config.capture_content && call.response_text
      content["usage"] = usage unless usage.empty?

      usage_metadata = {
        "prompt_token_count" => call.input_tokens,
        "candidates_token_count" => call.output_tokens,
        "total_token_count" => total_tokens(call),
        "cached_content_token_count" => call.cached_tokens,
        "thoughts_token_count" => call.thinking_tokens
      }.compact

      row(
        "LLM_RESPONSE", call.finished_at, ids, agent: call.agent,
        content: content.empty? ? nil : content,
        attributes: attributes(
          "model_version" => call.model,
          "usage_metadata" => usage_metadata.empty? ? nil : usage_metadata,
          "finish_reason" => call.finish_reason&.to_s,
          **request_attributes(call)
        ),
        latency_ms: latency(call)
      )
    end

    def error_row(call, ids)
      @truncated = call.truncated ? true : false
      message = error_message(call.error)
      row(
        "LLM_ERROR", call.finished_at, ids, agent: call.agent,
        attributes: attributes("model" => call.model, **request_attributes(call)),
        latency_ms: {"total_ms" => duration_ms(call)}.compact,
        status: "ERROR",
        error_message: message
      )
    end

    def row(event_type, at, ids, agent: nil, content: nil, attributes: nil, latency_ms: nil, status: "OK",
      error_message: nil)
      clean({
        "timestamp" => (at || Time.now).utc,
        "event_id" => Ids.event_id,
        "event_type" => event_type,
        "agent" => agent || @config.agent_name,
        "session_id" => @context[:session_id]&.to_s,
        "invocation_id" => ids[:invocation_id],
        "user_id" => @context[:user_id]&.to_s,
        "trace_id" => ids[:trace_id],
        "span_id" => ids[:span_id],
        "parent_span_id" => ids[:parent_span_id],
        "content" => content,
        "attributes" => attributes,
        "latency_ms" => (latency_ms.nil? || latency_ms.empty?) ? nil : latency_ms,
        "status" => status,
        "error_message" => error_message,
        "is_truncated" => @truncated,
        "content_parts" => []
      })
    end

    # What the app passes in, such as session_id or a model name, can hold
    # bytes that are not UTF-8, which would fail the whole insertAll request
    # and every row in it, or a NaN, which JSON has no way to write.
    def clean(value)
      case value
      when String then valid_utf8(value)
      when Float then value.finite? ? value : value.to_s
      when Hash then value.to_h { |k, v| [clean(k.to_s), clean(v)] }
      when Array then value.map { |v| clean(v) }
      else value
      end
    end

    def attributes(extra)
      extra.merge(
        "prompt_version" => @context[:prompt_version]&.to_s,
        "agent_trail" => {"version" => AgentTrail::VERSION, "schema_version" => Schema::VERSION}
      ).compact
    end

    # The provider's request ID and the client's retries, when it reports
    # them: what its support asks for, and a sign of rate limits.
    def request_attributes(call)
      {"request_id" => text(call.request_id), "retries" => call.retries}.compact
    end

    def latency(call)
      {"total_ms" => duration_ms(call), "time_to_first_token_ms" => call.time_to_first_token_ms}.compact
    end

    def duration_ms(call)
      return unless call.started_at && call.finished_at
      ((call.finished_at - call.started_at) * 1000).round
    end

    def total_tokens(call)
      return unless call.input_tokens && call.output_tokens
      call.input_tokens + call.output_tokens
    end

    # Error messages often quote what the user sent, so without
    # capture_content only the class is kept.
    def error_message(error)
      if error.is_a?(ErrorType)
        return text(error.name) unless @config.capture_content && error.message

        return text("#{error.name}: #{error.message}")
      end

      name = error.is_a?(Exception) ? error.class.name : "Error"
      return name unless @config.capture_content

      "#{name}: #{text(error.is_a?(Exception) ? error.message : error.to_s)}"
    end

    # A number stays a number unless redact changes its digits, as it would
    # a card or phone number sent as a JSON number.
    def number(value)
      return value unless @config.redact

      digits = value.to_s
      redacted = text(digits)
      (redacted == digits) ? value : redacted
    end

    def text(value)
      return if value.nil?
      value = valid_utf8(value.to_s)
      value = @config.redact.call(value) if @config.redact
      cut(value)
    end

    # Bytes that are not UTF-8 would make the whole row unwritable; they
    # become U+FFFD instead.
    def valid_utf8(value)
      return value if value.encoding == Encoding::UTF_8 && value.valid_encoding?
      if value.valid_encoding? && value.encoding != Encoding::BINARY
        return value.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end

      value.dup.force_encoding(Encoding::UTF_8).scrub
    end

    def cut(value)
      return value if value.length <= Schema::MAX_CONTENT_LENGTH
      @truncated = true
      value[0, Schema::MAX_CONTENT_LENGTH] + Schema::TRUNCATION_MARK
    end
  end
end
