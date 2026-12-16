# frozen_string_literal: true

# Checks the anthropic adapter against the real Anthropic API: a call, a
# stream, a tool runner and a failed call, inside with_context. It prints
# the rows agent_trail builds and what it checked; nothing is sent to
# BigQuery, and the API key is read from ANTHROPIC_API_KEY and never
# printed. A run costs a few thousand tokens of a small model.
#
#   ANTHROPIC_API_KEY=... bundle exec ruby bench/anthropic_live.rb
#   ANTHROPIC_MODEL=claude-sonnet-5-5 ...   # another model

require "bundler/setup"
require "agent_trail"
require "anthropic"
require "opentelemetry/sdk"
require "stringio"

abort "set ANTHROPIC_API_KEY" if ENV["ANTHROPIC_API_KEY"].to_s.empty?
MODEL = ENV.fetch("ANTHROPIC_MODEL", "claude-haiku-5-5")

class LookupOrder < Anthropic::BaseTool
  doc "Looks up an order by its number and says what happened to it"

  class Input < Anthropic::BaseModel
    required :id, Integer
  end

  input_schema Input

  def call(input) = "Order #{input.id} was charged twice on 2026-12-01; a refund is pending."
end

rows = []
log = StringIO.new
config = AgentTrail::Configuration.new.tap do |c|
  c.agent_name = "live_check"
  c.capture_content = true
end
processor = AgentTrail::Anthropic::SpanProcessor.new(sink: ->(written) { rows.concat(written) }, config: config,
  logger: Logger.new(log))
provider = AgentTrail::Anthropic.send(:private_provider).tap { |p| p.add_span_processor(processor) }
subscriptions = AgentTrail::RubyLLM::Subscriber.subscribe(sink: ->(written) { rows.concat(written) }, config: config,
  logger: Logger.new(log))
client = Anthropic::Client.new(open_telemetry: {tracer_provider: provider, traces: {content_mode: :content}})
messages = ->(text) { [{role: "user", content: text}] }

checks = []
check = ->(label, ok) { checks << [label, ok] }
of = ->(session, type) { rows.select { |r| r["session_id"] == session && r["event_type"] == type } }

AgentTrail.with_context(session_id: "live-call", user_id: "u-1", prompt_version: "v1") do
  client.messages.create(model: MODEL, max_tokens: 50, system: "Answer in one short sentence.",
    messages: messages.call("What is 2 + 2?"))
end
stream = AgentTrail.with_context(session_id: "live-stream", user_id: "u-2", prompt_version: "v1") do
  client.messages.stream(model: MODEL, max_tokens: 50, messages: messages.call("Count from 1 to 5."))
end
AgentTrail.with_context(session_id: "someone-else", user_id: "u-3") { stream.accumulated_text }
AgentTrail.with_context(session_id: "live-tools", user_id: "u-4", prompt_version: "v1") do
  client.beta.messages.tool_runner(model: MODEL, max_tokens: 300, tools: [LookupOrder.new],
    messages: messages.call("Why was I charged twice for order 7? Use the tool.")).run_until_finished
end
AgentTrail.with_context(session_id: "live-error", user_id: "u-5") do
  client.messages.create(model: "claude-no-such-model", max_tokens: 10, messages: messages.call("Hi"))
rescue Anthropic::Errors::APIError
  nil
end
subscriptions.each { |s| ActiveSupport::Notifications.unsubscribe(s) }

rows.each do |r|
  attributes = r["attributes"] || {}
  usage = r.dig("content", "usage")
  puts [
    r["session_id"].to_s.ljust(12), r["event_type"].ljust(20), r["agent"].to_s.ljust(10),
    "model=#{attributes["model"] || attributes["model_version"]}", ("usage=#{usage}" if usage),
    ("ttft=#{r.dig("latency_ms", "time_to_first_token_ms")}" if r.dig("latency_ms", "time_to_first_token_ms")),
    ("finish=#{attributes["finish_reason"]}" if attributes["finish_reason"]),
    ("request_id=#{attributes["request_id"]}" if attributes["request_id"]),
    ("error=#{r["error_message"]}" if r["error_message"]),
    ("truncated" if r["is_truncated"])
  ].compact.join(" ")
end

response = of.call("live-call", "LLM_RESPONSE").first
check.call("a call: tokens, finish reason and request ID", response && response.dig("content", "usage", "prompt").to_i.positive? &&
    response.dig("attributes", "finish_reason") == "end_turn" && response.dig("attributes", "request_id").to_s.start_with?("req_"))
check.call("a call: its prompt and reply", response && of.call("live-call", "LLM_REQUEST").first&.dig("content", "prompt") &&
  !response.dig("content", "response").to_s.empty?)
check.call("a call: INVOCATION rows in the same trace", of.call("live-call", "INVOCATION_COMPLETED").first&.dig("trace_id") == response&.dig("trace_id"))
streamed = of.call("live-stream", "LLM_RESPONSE").first
check.call("a stream read in another user's block: recorded as its own block's, with time to first token", streamed && streamed.dig("latency_ms", "time_to_first_token_ms").to_i.positive? && of.call("someone-else", "LLM_RESPONSE").empty? &&
    of.call("live-stream", "INVOCATION_STARTING").any?)
agent = of.call("live-tools", "AGENT_STARTING").first
tool = of.call("live-tools", "TOOL_COMPLETED").first
check.call("a tool runner: AGENT rows, the tool run and the calls under it", agent && tool && tool.dig("content", "tool") == "lookup_order" &&
    rows.select { |r| r["session_id"] == "live-tools" && r["event_type"].start_with?("LLM_", "TOOL_") }
      .all? { |r| r["parent_span_id"] == agent["span_id"] })
error = of.call("live-error", "LLM_ERROR").first
check.call("a failed call: LLM_ERROR with the error type and request ID", error && error["error_message"].to_s.start_with?("not_found_error") && error.dig("attributes", "request_id").to_s.start_with?("req_"))
check.call("no warnings or dropped spans", log.string.empty?)

puts
checks.each { |label, ok| puts "#{ok ? "PASS" : "FAIL"}  #{label}" }
puts log.string unless log.string.empty?
exit((checks.all? { |_, ok| ok }) ? 0 : 1)
