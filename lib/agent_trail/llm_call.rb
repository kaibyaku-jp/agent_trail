# frozen_string_literal: true

module AgentTrail
  # One finished call to a model, as an adapter (such as the RubyLLM one)
  # saw it. Times are Time objects; token counts may be nil when the
  # provider does not report them. error is the exception or message when
  # the call failed.
  LlmCall = Struct.new(
    :model, :started_at, :finished_at, :time_to_first_token_ms,
    :system_prompt, :messages, :response_text,
    :input_tokens, :output_tokens, :finish_reason, :error,
    :trace_id, :parent_span_id, :invocation_id
  )
end
