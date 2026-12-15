# frozen_string_literal: true

require "ruby_llm"
require "stringio"
require_relative "../support/fake_openai"

# Runs the real RubyLLM gem against FakeOpenAI, a local stand-in for the OpenAI
# chat completions API, and checks the rows agent_trail builds from what
# RubyLLM itself instruments. The unit specs fake RubyLLM's payloads; this one
# notices when a RubyLLM release changes them.
module RealRubyLLM
  class << self
    attr_accessor :server
  end

  # The deferred context resolves when an agent builds its chat, so it reaches
  # the server the spec started. Wiring instrumenter is what the RubyLLM
  # railtie does in a Rails app.
  CONTEXT = -> {
    RubyLLM.context do |c|
      c.openai_api_key = "test"
      c.openai_api_base = RealRubyLLM.server.base_url
      c.openai_protocol = :chat_completions
      c.instrumenter = ActiveSupport::Notifications
    end
  }

  class ResearchAgent < RubyLLM::Agent
    model "gpt-4o-mini", provider: :openai
    context CONTEXT
    description "Looks up orders"
    instructions "You research orders."
  end

  class SupportAgent < RubyLLM::Agent
    model "gpt-4o-mini", provider: :openai
    context CONTEXT
    description "Answers customers"
    instructions "You are a support agent."
    tools ResearchAgent
  end
end

RSpec.describe "agent_trail with the real RubyLLM gem" do
  before(:context) { RealRubyLLM.server = FakeOpenAI.new }
  after(:context) { RealRubyLLM.server.stop }

  let(:config) do
    AgentTrail::Configuration.new.tap do |c|
      c.agent_name = "support_app"
      c.capture_content = true
    end
  end
  let(:rows) { [] }
  let(:log) { StringIO.new }
  let!(:subscriptions) do
    AgentTrail::RubyLLM::Subscriber.subscribe(sink: ->(written) { rows.concat(written) }, config: config, logger: Logger.new(log))
  end

  after do
    subscriptions.each { |s| ActiveSupport::Notifications.unsubscribe(s) }
    expect(log.string).to be_empty
  end

  def ask(&stream)
    AgentTrail.with_context(session_id: "s-1", prompt_version: "v1") do
      RealRubyLLM::SupportAgent.new.ask("I was charged twice", &stream)
    end
  end

  def of(type, agent) = rows.find { |r| r["event_type"] == type && r["agent"] == agent }

  it "records an agent run, its calls and its sub-agent as one trace" do
    expect(ask.content).to eq("Your refund is on its way.")

    expect(rows.map { |r| r["event_type"] }).to eq(%w[
      LLM_REQUEST LLM_RESPONSE
      LLM_REQUEST LLM_RESPONSE AGENT_STARTING AGENT_COMPLETED
      TOOL_STARTING TOOL_COMPLETED
      LLM_REQUEST LLM_RESPONSE
      AGENT_STARTING AGENT_COMPLETED
      INVOCATION_STARTING INVOCATION_COMPLETED
    ])
    expect(rows.map { |r| r["trace_id"] }.uniq.size).to eq(1)
    expect(rows.map { |r| r["session_id"] }.uniq).to eq(["s-1"])

    invocation = of("INVOCATION_STARTING", "support_app")
    support = of("AGENT_STARTING", "RealRubyLLM::SupportAgent")
    research = of("AGENT_STARTING", "RealRubyLLM::ResearchAgent")
    expect(support["parent_span_id"]).to eq(invocation["span_id"])
    expect(research["parent_span_id"]).to eq(support["span_id"])
    expect(of("TOOL_STARTING", "RealRubyLLM::SupportAgent")["parent_span_id"]).to eq(support["span_id"])
    expect(of("LLM_REQUEST", "RealRubyLLM::ResearchAgent")["parent_span_id"]).to eq(research["span_id"])

    expect(support["content"]).to eq("text_summary" => "You are a support agent.")
    expect(support["attributes"]).to include(
      "agent_description" => "Answers customers", "model" => "gpt-4o-mini", "sub_agents" => ["real_ruby_llm_research_agent"]
    )
    expect(of("TOOL_STARTING", "RealRubyLLM::SupportAgent")["content"]).to eq(
      "tool" => "real_ruby_llm_research_agent", "tool_origin" => "SUB_AGENT", "args" => {"task" => "Find order 7"}
    )

    request, response = rows.first(2)
    expect(request["content"]).to eq("prompt" => [{"role" => "user", "content" => "I was charged twice"}])
    expect(request["attributes"]).to include("model" => "gpt-4o-mini", "tools" => ["real_ruby_llm_research_agent"])
    expect(response["attributes"]).to include(
      "finish_reason" => "tool_calls",
      "usage_metadata" => {"prompt_token_count" => 50, "candidates_token_count" => 7, "total_token_count" => 57}
    )
    expect(rows.select { |r| r["event_type"] == "LLM_RESPONSE" }).to all(satisfy { |r| r["latency_ms"]["total_ms"] >= 0 })
  end

  it "records time to first token only for replies streamed through AgentTrail.stream" do
    chunks = []
    expect(ask(&AgentTrail.stream { |chunk| chunks << chunk }).content).to eq("Your refund is on its way.")
    expect(chunks).not_to be_empty

    streamed = rows.select { |r| r["event_type"] == "LLM_RESPONSE" }.map { |r| r["latency_ms"] }
    # Sub-agents do not stream, so the ResearchAgent call has no first token.
    expect(streamed.map { |l| l.key?("time_to_first_token_ms") }).to eq([true, false, true])
    expect(streamed.filter_map { |l| l["time_to_first_token_ms"] }).to all(be >= FakeOpenAI::FIRST_CHUNK_DELAY * 1000 * 0.9)

    rows.clear
    ask
    expect(rows.select { |r| r["event_type"] == "LLM_RESPONSE" }.flat_map { |r| r["latency_ms"].keys }).not_to include("time_to_first_token_ms")
  end
end
