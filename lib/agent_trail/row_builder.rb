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
      span_id = Ids.span_id
      ids = {
        trace_id: call.trace_id || Ids.trace_id,
        span_id: span_id,
        parent_span_id: call.parent_span_id,
        invocation_id: call.invocation_id
      }
      [request_row(call, ids), call.error ? error_row(call, ids) : response_row(call, ids)]
    end

    private

    def request_row(call, ids)
      @truncated = false
      content = if @config.capture_content
        {
          "system_prompt" => text(call.system_prompt),
          "prompt" => Array(call.messages).map { |m| {"role" => m[:role].to_s, "content" => text(m[:content])} }
        }.compact
      end

      row(
        "LLM_REQUEST", call.started_at, ids,
        content: content,
        attributes: attributes("model" => call.model)
      )
    end

    def response_row(call, ids)
      @truncated = false
      usage = {"prompt" => call.input_tokens, "completion" => call.output_tokens, "total" => total_tokens(call)}.compact
      content = {}
      content["response"] = text(call.response_text) if @config.capture_content && call.response_text
      content["usage"] = usage unless usage.empty?

      usage_metadata = {
        "prompt_token_count" => call.input_tokens,
        "candidates_token_count" => call.output_tokens,
        "total_token_count" => total_tokens(call)
      }.compact

      row(
        "LLM_RESPONSE", call.finished_at, ids,
        content: content.empty? ? nil : content,
        attributes: attributes(
          "model_version" => call.model,
          "usage_metadata" => usage_metadata.empty? ? nil : usage_metadata,
          "finish_reason" => call.finish_reason&.to_s
        ),
        latency_ms: latency(call)
      )
    end

    def error_row(call, ids)
      @truncated = false
      message = error_message(call.error)
      row(
        "LLM_ERROR", call.finished_at, ids,
        attributes: attributes("model" => call.model),
        latency_ms: {"total_ms" => duration_ms(call)}.compact,
        status: "ERROR",
        error_message: message
      )
    end

    def row(event_type, at, ids, content: nil, attributes: nil, latency_ms: nil, status: "OK", error_message: nil)
      {
        "timestamp" => (at || Time.now).utc,
        "event_id" => Ids.event_id,
        "event_type" => event_type,
        "agent" => @config.agent_name,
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
      }
    end

    def attributes(extra)
      extra.merge(
        "prompt_version" => @context[:prompt_version]&.to_s,
        "agent_trail" => {"version" => AgentTrail::VERSION, "schema_version" => Schema::VERSION}
      ).compact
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
      name = error.is_a?(Exception) ? error.class.name : "Error"
      return name unless @config.capture_content

      "#{name}: #{text(error.is_a?(Exception) ? error.message : error.to_s)}"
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
