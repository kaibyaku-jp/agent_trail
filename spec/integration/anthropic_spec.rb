# frozen_string_literal: true

require "anthropic"
require "opentelemetry/sdk"
require "stringio"
require_relative "../support/fake_anthropic"

# Runs the real anthropic gem against FakeAnthropic, a local stand-in for the
# Messages API, and checks the rows agent_trail builds from the spans the gem
# makes itself.
module RealAnthropic
  class LookupOrder < Anthropic::BaseTool
    doc "Looks up an order"

    class Input < Anthropic::BaseModel
      required :id, Integer
    end

    input_schema Input

    def call(input) = "charged twice on #{input.id}"
  end
end

RSpec.describe "agent_trail with the real anthropic gem" do
  before(:context) { @server = FakeAnthropic.new }
  after(:context) { @server.stop }

  let(:config) do
    AgentTrail::Configuration.new.tap do |c|
      c.agent_name = "support_app"
      c.capture_content = capture_content
    end
  end
  let(:capture_content) { true }
  let(:content_mode) { :content }
  let(:rows) { [] }
  let(:log) { StringIO.new }
  let(:processor) do
    AgentTrail::Anthropic::SpanProcessor.new(sink: ->(written) { rows.concat(written) }, config: config,
      logger: Logger.new(log))
  end
  let(:provider) { OpenTelemetry::SDK::Trace::TracerProvider.new.tap { |p| p.add_span_processor(processor) } }
  # The subscriber writes the INVOCATION_* rows, as AgentTrail.start wires it.
  let!(:subscriptions) do
    AgentTrail::RubyLLM::Subscriber.subscribe(sink: ->(written) { rows.concat(written) }, config: config, logger: Logger.new(log))
  end

  after { subscriptions.each { |s| ActiveSupport::Notifications.unsubscribe(s) } }
  let(:client) do
    Anthropic::Client.new(api_key: "test", base_url: @server.base_url, max_retries: 0,
      open_telemetry: {tracer_provider: provider, traces: {content_mode: content_mode}})
  end

  def ask(**params)
    client.messages.create(model: "claude-sonnet-5-5", max_tokens: 100, messages: [{role: "user", content: "Was I charged twice?"}],
      **params)
  end

  def in_context(&) = AgentTrail.with_context(session_id: "s-1", user_id: "u-1", prompt_version: "v1", &)

  def of(type) = rows.find { |r| r["event_type"] == type }

  it "records a call as LLM_REQUEST and LLM_RESPONSE in the block's trace and invocation" do
    in_context { ask(temperature: 0.2) }

    expect(rows.map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE INVOCATION_STARTING INVOCATION_COMPLETED])
    invocation = of("INVOCATION_STARTING")
    request = of("LLM_REQUEST")
    response = of("LLM_RESPONSE")
    expect(rows.map { |r| r["trace_id"] }.uniq).to eq([invocation["trace_id"]])
    expect(rows.map { |r| r["invocation_id"] }.uniq).to eq([invocation["invocation_id"]])
    expect(request).to include("parent_span_id" => invocation["span_id"], "agent" => "support_app",
      "session_id" => "s-1", "user_id" => "u-1")
    expect(response["span_id"]).to eq(request["span_id"])
    expect(request["attributes"]).to include("model" => "claude-sonnet-5-5", "prompt_version" => "v1",
      "llm_config" => {"temperature" => 0.2, "max_output_tokens" => 100})
    expect(response["content"]["usage"]).to eq("prompt" => 60, "completion" => 7, "total" => 67)
    expect(response["attributes"]).to include("model_version" => "claude-sonnet-5-5", "finish_reason" => "end_turn")
    expect(response["attributes"]["usage_metadata"]).to include("prompt_token_count" => 60, "cached_content_token_count" => 10)
    expect(response["latency_ms"]["total_ms"]).to be >= 0
    expect(log.string).to be_empty
  end

  it "keeps the prompt and reply with capture_content" do
    in_context { ask(system: "You are support.") }

    expect(of("LLM_REQUEST")["content"]).to eq("prompt" => [{"role" => "user", "content" => "Was I charged twice?"}])
    expect(of("LLM_RESPONSE")["content"]["response"]).to eq(FakeAnthropic::ANSWER)
  end

  context "with content_history :full" do
    before { config.content_history = :full }

    it "keeps the system prompt and the whole history" do
      history = [
        {role: "user", content: "Hi"}, {role: "assistant", content: "Hello"}, {role: "user", content: "Order 7?"}
      ]
      in_context { ask(system: "You are support.", messages: history) }

      expect(of("LLM_REQUEST")["content"]).to eq(
        "system_prompt" => "You are support.",
        "prompt" => [
          {"role" => "user", "content" => "Hi"}, {"role" => "assistant", "content" => "Hello"},
          {"role" => "user", "content" => "Order 7?"}
        ]
      )
    end
  end

  it "keeps only what is new since the model's last answer by default" do
    history = [{role: "user", content: "Hi"}, {role: "assistant", content: "Hello"}, {role: "user", content: "Order 7?"}]
    in_context { ask(system: "You are support.", messages: history) }

    expect(of("LLM_REQUEST")["content"]).to eq("prompt" => [{"role" => "user", "content" => "Order 7?"}])
  end

  context "without capture_content" do
    let(:capture_content) { false }

    it "keeps no text, only the usage" do
      in_context { ask(system: "You are support.") }

      expect(of("LLM_REQUEST")["content"]).to be_nil
      expect(of("LLM_RESPONSE")["content"]).to eq("usage" => {"prompt" => 60, "completion" => 7, "total" => 67})
    end
  end

  context "when the client leaves the text off its spans" do
    let(:content_mode) { :metadata_only }

    it "says once how to turn it on" do
      in_context { 2.times { ask } }

      expect(of("LLM_REQUEST")["content"]).to be_nil
      expect(log.string.scan("content_mode: :content").size).to eq(1)
    end
  end

  it "times the first chunk of a stream" do
    in_context do
      stream = client.messages.stream(model: "claude-sonnet-5-5", max_tokens: 100, messages: [{role: "user", content: "Hi"}])
      stream.text.each { |_| nil }
    end

    response = of("LLM_RESPONSE")
    expect(response["latency_ms"]["time_to_first_token_ms"]).to be >= (FakeAnthropic::FIRST_CHUNK_DELAY * 1000 * 0.9)
    expect(response["content"]["response"]).to eq(FakeAnthropic::ANSWER)
  end

  it "records a tool runner as an agent with its calls and tool runs under it" do
    in_context do
      client.beta.messages.tool_runner(model: "claude-sonnet-5-5", max_tokens: 100,
        messages: [{role: "user", content: "Check order 7"}], tools: [RealAnthropic::LookupOrder.new]).run_until_finished
    end

    expect(rows.map { |r| r["event_type"] }).to eq(%w[
      LLM_REQUEST LLM_RESPONSE TOOL_STARTING TOOL_COMPLETED LLM_REQUEST LLM_RESPONSE
      AGENT_STARTING AGENT_COMPLETED INVOCATION_STARTING INVOCATION_COMPLETED
    ])
    invocation = of("INVOCATION_STARTING")
    agent = of("AGENT_STARTING")
    expect(rows.map { |r| r["trace_id"] }.uniq).to eq([invocation["trace_id"]])
    expect(agent).to include("parent_span_id" => invocation["span_id"], "agent" => "support_app")
    expect(agent["attributes"]).to include("model" => "claude-sonnet-5-5")
    children = rows.select { |r| r["event_type"].start_with?("LLM_", "TOOL_") }
    expect(children.map { |r| r["parent_span_id"] }.uniq).to eq([agent["span_id"]])

    tool = of("TOOL_COMPLETED")
    expect(tool["content"]).to eq("tool" => "lookup_order", "tool_origin" => "LOCAL",
      "result" => [{"type" => "text", "text" => "charged twice on 7"}])
    expect(of("TOOL_STARTING")["content"]).to include("args" => {"id" => 7})
    expect(rows.reverse.find { |r| r["event_type"] == "LLM_REQUEST" }["content"]["prompt"].first["content"])
      .to include("charged twice on 7")
  end

  it "records a failed call as LLM_ERROR with the error type only" do
    in_context do
      ask(model: "overloaded")
    rescue Anthropic::Errors::APIStatusError
      nil
    end

    error = of("LLM_ERROR")
    expect(error).to include("status" => "ERROR", "error_message" => "overloaded_error")
    expect(error["attributes"]).to include("model" => "overloaded")
  end

  it "uses the span's own trace outside with_context" do
    ask

    expect(rows.map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE])
    expect(of("LLM_REQUEST")).to include("invocation_id" => nil, "parent_span_id" => nil)
    expect(of("LLM_REQUEST")["trace_id"]).to match(/\A\h{32}\z/)
  end

  it "keeps or drops whole conversations by sample_rate" do
    config.sample_rate = 0.0
    in_context { ask }

    expect(rows).to be_empty
  end

  it "ignores spans of other libraries" do
    provider.tracer("some.other.library").in_span("anthropic.messages.create", attributes: {"gen_ai.operation.name" => "chat"}) { nil }

    expect(rows).to be_empty
  end

  it "records nothing when disabled" do
    config.enabled = false
    in_context { ask }

    expect(rows).to be_empty
  end
end
