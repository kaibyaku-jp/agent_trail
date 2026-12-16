# frozen_string_literal: true

module AgentTrail
  # One finished call to a model, as an adapter (such as the RubyLLM one)
  # saw it. Times are Time objects; token counts may be nil when the
  # provider does not report them. error is the exception or message when
  # the call failed. agent overrides config.agent_name for this call.
  # span_id, when set, is the call's span from the client library's own
  # tracing; otherwise a new one is made. request_id is the provider's ID
  # for the request, for its support; retries counts the times the client
  # sent it again. truncated says the client library already cut the text.
  #
  # input_tokens counts the whole prompt, cached tokens included, as the
  # ADK plugin's prompt_token_count does; cached_tokens is the part served
  # from the provider's prompt cache. tools lists the tool names offered to
  # the model; llm_config holds settings such as temperature.
  LlmCall = Struct.new(
    :model, :started_at, :finished_at, :time_to_first_token_ms,
    :system_prompt, :messages, :response_text,
    :input_tokens, :output_tokens, :finish_reason, :error,
    :trace_id, :parent_span_id, :invocation_id, :agent,
    :cached_tokens, :thinking_tokens, :tools, :llm_config, :span_id,
    :request_id, :retries, :truncated
  )

  # One finished tool call. origin is the ADK tool_origin: LOCAL, MCP or
  # SUB_AGENT. error is the exception the tool raised, or the error a tool
  # returned instead of a result.
  ToolCall = Struct.new(
    :name, :origin, :args, :result, :error, :started_at, :finished_at,
    :trace_id, :parent_span_id, :invocation_id, :agent, :span_id, :truncated
  )

  # One run of an agent: RubyLLM's agent.ruby_llm event. instruction is the
  # agent's system prompt; sub_agents names the agents it can hand work to.
  AgentRun = Struct.new(
    :name, :description, :model, :instruction, :sub_agents, :started_at, :finished_at, :error,
    :trace_id, :span_id, :parent_span_id, :invocation_id
  )

  # An error known by its type, such as "overloaded_error", as a client
  # library's tracing reports it. message, when there is one, is kept only
  # with capture_content, like any other error message.
  ErrorType = Data.define(:name, :message) do
    def initialize(name:, message: nil) = super
  end

  # One outermost with_context block that recorded at least one call.
  Invocation = Struct.new(:trace_id, :span_id, :invocation_id, :started_at, :finished_at, :error)
end
