# frozen_string_literal: true

require "stringio"

# These fakes have only what the subscriber reads from RubyLLM 2.2.3's
# chat.ruby_llm payload, which RubyLLM fills in inside the instrumented block.
module RubyLLMFakes
  Message = Struct.new(:role, :content, :tokens, :finish_reason)
  Tokens = Struct.new(:input, :output)
  Content = Struct.new(:text)

  # Content whose text must not be read.
  class Untouchable
    def text = raise("read the text")

    def to_s = raise("read the text")
  end
end

RSpec.describe AgentTrail::RubyLLM::Subscriber do
  let(:config) { AgentTrail::Configuration.new.tap { |c| c.agent_name = "support_bot" } }
  let(:written) { [] }
  let(:log) { StringIO.new }
  let(:subscriber) { described_class.new(sink: ->(rows) { written.concat(rows) }, config: config, logger: Logger.new(log)) }
  let!(:subscription) { ActiveSupport::Notifications.subscribe("chat.ruby_llm", subscriber) }

  after { ActiveSupport::Notifications.unsubscribe(subscription) }

  def message(role, content) = RubyLLMFakes::Message.new(role: role, content: content)

  def chat(model: "claude-sonnet-5-5", reply: "It ships today.", raise_error: nil, messages: nil)
    payload = {
      model: model,
      input_messages: messages || [
        message(:system, "You are a support bot."),
        message(:user, RubyLLMFakes::Content.new("Where is my order?"))
      ]
    }
    ActiveSupport::Notifications.instrument("chat.ruby_llm", payload) do |event|
      raise raise_error if raise_error
      response = RubyLLMFakes::Message.new(role: :assistant, content: reply, tokens: RubyLLMFakes::Tokens.new(120, 30), finish_reason: :stop)
      event[:response] = response
      event[:response_model] = model
      event[:tokens] = response.tokens
    end
  end

  it "writes each chat.ruby_llm event as an LLM_REQUEST row and an LLM_RESPONSE row" do
    AgentTrail.with_context(session_id: "c-1", user_id: 42, prompt_version: "v1") { chat }

    expect(written.map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE])
    expect(written.last["content"]).to eq("usage" => {"prompt" => 120, "completion" => 30, "total" => 150})
    expect(written.last["attributes"]).to include("model_version" => "claude-sonnet-5-5", "finish_reason" => "stop")
    expect(written.first.values_at("agent", "session_id", "user_id")).to eq(%w[support_bot c-1 42])
  end

  it "times the request row at the start of the call and the response at its end" do
    chat
    request, response = written

    expect(response["timestamp"]).to be >= request["timestamp"]
    expect(response["latency_ms"]).to eq("total_ms" => ((response["timestamp"] - request["timestamp"]) * 1000).round)
  end

  it "shares one trace and invocation across the calls in a with_context block" do
    AgentTrail.with_context(session_id: "c-1", prompt_version: "v1") do
      chat
      AgentTrail.with_context(user_id: 1) { chat }
    end
    AgentTrail.with_context(session_id: "c-2", prompt_version: "v1") { chat }

    first, second, third = written.each_slice(2).map(&:first)
    expect(second.values_at("trace_id", "invocation_id")).to eq(first.values_at("trace_id", "invocation_id"))
    expect(third["trace_id"]).not_to eq(first["trace_id"])
    expect(first["invocation_id"]).to match(/\Ae-\h{8}-/)
    expect(first["span_id"]).not_to eq(second["span_id"])
  end

  it "keeps a call outside any block on a trace of its own, with no invocation" do
    chat
    expect(written.first["trace_id"]).to match(/\A\h{32}\z/)
    expect(written.first["invocation_id"]).to be_nil
  end

  describe "with capture_content on" do
    let(:history) do
      [
        message(:system, "You are a support bot."),
        message(:user, "Where is my order?"),
        message(:assistant, "Let me check."),
        message(:tool, "shipped"),
        message(:user, "And the invoice?")
      ]
    end

    before { config.capture_content = true }

    it "records the prompt and the reply" do
      chat

      expect(written.first["content"]).to eq("prompt" => [{"role" => "user", "content" => "Where is my order?"}])
      expect(written.last["content"]["response"]).to eq("It ships today.")
    end

    it "keeps only what is new since the model last answered, by default" do
      chat(messages: history)

      expect(written.first["content"]).to eq(
        "prompt" => [{"role" => "tool", "content" => "shipped"}, {"role" => "user", "content" => "And the invoice?"}]
      )
    end

    it "keeps the system prompt and the whole history with content_history :full" do
      config.content_history = :full
      chat(messages: history)

      expect(written.first["content"]["system_prompt"]).to eq("You are a support bot.")
      expect(written.first["content"]["prompt"].map { |m| m["role"] }).to eq(%w[user assistant tool user])
    end

    it "passes error messages through redact" do
      config.redact = ->(text) { text.gsub(/\S+@\S+/, "[email]") }
      expect { chat(raise_error: ArgumentError.new("bad address a@example.com")) }.to raise_error(ArgumentError)

      expect(written.last["error_message"]).to eq("ArgumentError: bad address [email]")
    end
  end

  it "does not read message text when capture_content is off" do
    chat(messages: [message(:user, RubyLLMFakes::Untouchable.new)] * 50)

    expect(written.map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE])
    expect(log.string).not_to include("dropped")
  end

  it "writes LLM_ERROR when the call raised, and lets the error reach the app" do
    expect { chat(raise_error: ArgumentError.new("bad model")) }.to raise_error(ArgumentError, "bad model")

    expect(written.last).to include("event_type" => "LLM_ERROR", "status" => "ERROR", "error_message" => "ArgumentError")
  end

  it "writes nothing when disabled" do
    config.enabled = false
    chat
    expect(written).to be_empty
  end

  describe "sample_rate" do
    def sampled_subscriber(rand)
      described_class.new(sink: ->(rows) { written.concat(rows) }, config: config, logger: Logger.new(log),
        random: instance_double(Random, rand: rand))
    end

    def event = ActiveSupport::Notifications::Event.new("chat.ruby_llm", 0.0, 5.0, "id", {model: "m"})

    before { config.sample_rate = 0.5 }

    it "keeps or drops a whole call outside with_context at random" do
      sampled_subscriber(0.7).call(event)
      expect(written).to be_empty

      sampled_subscriber(0.2).call(event)
      expect(written.size).to eq(2)
    end

    it "keeps or drops every call of a trace together" do
      kept_per_trace = Array.new(200) do
        AgentTrail.with_context(session_id: "c") do
          3.times { sampled_subscriber(0.0).call(event) }
          count = written.size
          written.clear
          count
        end
      end

      expect(kept_per_trace.uniq).to contain_exactly(0, 6)
      expect(kept_per_trace.count(6)).to be_within(40).of(100)
    end

    it "keeps everything at 1 and nothing at 0" do
      config.sample_rate = 0
      AgentTrail.with_context(session_id: "c") { sampled_subscriber(0.0).call(event) }
      expect(written).to be_empty

      config.sample_rate = 1
      AgentTrail.with_context(session_id: "c") { sampled_subscriber(0.99).call(event) }
      expect(written.size).to eq(2)
    end
  end

  it "warns once when no prompt_version is given" do
    2.times { chat }
    expect(log.string.scan("no prompt_version").size).to eq(1)
  end

  it "does not warn when a prompt_version is given" do
    AgentTrail.with_context(prompt_version: "v1") { chat }
    expect(log.string).not_to include("prompt_version")
  end

  it "never lets a failure in the sink reach the app" do
    failing = described_class.new(sink: ->(_) { raise IOError, "disk full" }, config: config, logger: Logger.new(log))
    failing_subscription = ActiveSupport::Notifications.subscribe("chat.ruby_llm", failing)

    expect { AgentTrail.with_context(prompt_version: "v1") { chat } }.not_to raise_error
    expect(log.string).to include("agent_trail dropped an LLM call: IOError\n")
    expect(log.string).not_to include("disk full")
  ensure
    ActiveSupport::Notifications.unsubscribe(failing_subscription)
  end

  it "ignores other RubyLLM events" do
    ActiveSupport::Notifications.instrument("tool_call.ruby_llm", {}) {}
    expect(written).to be_empty
  end

  describe ".subscribe" do
    it "subscribes a new subscriber to chat.ruby_llm" do
      sub = described_class.subscribe(sink: ->(rows) { written.concat(rows) }, config: config, logger: Logger.new(log))
      written.clear
      ActiveSupport::Notifications.unsubscribe(subscription)
      chat
      expect(written.size).to eq(2)
    ensure
      ActiveSupport::Notifications.unsubscribe(sub)
    end
  end
end
