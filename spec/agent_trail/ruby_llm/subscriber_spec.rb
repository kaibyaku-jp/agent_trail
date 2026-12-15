# frozen_string_literal: true

require "securerandom"

require "stringio"

# These fakes have only what the subscriber reads from RubyLLM 2.2.3's
# chat.ruby_llm payload, which RubyLLM fills in inside the instrumented block.
module RubyLLMFakes
  Message = Struct.new(:role, :content, :tokens, :finish_reason)
  Tokens = Struct.new(:input, :output)
  Content = Struct.new(:text)
  Chat = Struct.new(:model, :messages, :tools)
  Model = Struct.new(:id)
  Chunk = Struct.new(:content, :index)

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
  let!(:subscription) { ActiveSupport::Notifications.subscribe(described_class::EVENTS, subscriber) }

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
    chat
    expect(written.map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE])

    written.clear
    AgentTrail.with_context(session_id: "c-1", user_id: 42, prompt_version: "v1") { chat }
    written.pop(2) # the INVOCATION_* rows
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

    first, second, third = written.select { |r| r["event_type"] == "LLM_REQUEST" }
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

    before do
      config.sample_rate = 0.5
      # Only the subscribers below record; INVOCATION_* rows are tested apart.
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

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

    it "samples by the random end of trace IDs that begin with a timestamp, like AWS X-Ray's" do
      require "opentelemetry"
      kept = Array.new(200) do |i|
        id = format("%08x", Time.now.to_i + i) + SecureRandom.hex(12)
        span = OpenTelemetry::Trace.non_recording_span(OpenTelemetry::Trace::SpanContext.new(trace_id: [id].pack("H*")))
        OpenTelemetry::Trace.with_span(span) do
          AgentTrail.with_context(session_id: "c") { sampled_subscriber(0.0).call(event) }
        end
        written.size.positive?.tap { written.clear }
      end

      expect(kept.count(true)).to be_within(40).of(100)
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
    expect(log.string).to include("agent_trail dropped a chat.ruby_llm event: IOError\n")
    expect(log.string).not_to include("disk full")
  ensure
    ActiveSupport::Notifications.unsubscribe(failing_subscription)
  end

  it "ignores other RubyLLM events" do
    ActiveSupport::Notifications.instrument("embedding.ruby_llm", {}) {}
    ActiveSupport::Notifications.instrument("tool_calls_capped.ruby_llm", {}) {}
    expect(written).to be_empty
  end

  describe ".subscribe" do
    it "subscribes a new subscriber to RubyLLM's events, agent runs included" do
      subs = described_class.subscribe(sink: ->(rows) { written.concat(rows) }, config: config, logger: Logger.new(log))
      written.clear
      ActiveSupport::Notifications.unsubscribe(subscription)
      ActiveSupport::Notifications.instrument("agent.ruby_llm", agent_name: "SupportAgent") { chat }
      expect(written.map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE AGENT_STARTING AGENT_COMPLETED])
    ensure
      subs&.each { |sub| ActiveSupport::Notifications.unsubscribe(sub) }
    end
  end

  # What RubyLLM 2.2.3's Chat#execute_tool instruments. The tool is any
  # object; only its class name is read.
  def tool_call(name: "lookup_order", args: {order_id: 7}, result: {status: "shipped"}, raise_error: nil, tool: Object.new,
    agent_name: nil)
    payload = {tool: tool, tool_name: name, tool_arguments: args, tool_call_id: "call_1", agent_name: agent_name}.compact
    ActiveSupport::Notifications.instrument("tool_call.ruby_llm", payload) do |event|
      raise raise_error if raise_error
      event[:result] = result
    end
  end

  describe "tool calls" do
    it "writes TOOL_STARTING and TOOL_COMPLETED on one span, with the tool's name and origin" do
      AgentTrail.with_context(prompt_version: "v1") { tool_call }
      starting, completed = written.select { |r| r["event_type"].start_with?("TOOL_") }

      expect([starting["event_type"], completed["event_type"]]).to eq(%w[TOOL_STARTING TOOL_COMPLETED])
      expect(starting["content"]).to eq("tool" => "lookup_order", "tool_origin" => "LOCAL")
      expect(completed["content"]).to eq("tool" => "lookup_order", "tool_origin" => "LOCAL")
      expect(completed["span_id"]).to eq(starting["span_id"])
      expect(completed["latency_ms"]).to include("total_ms")
      expect(completed["timestamp"]).to be >= starting["timestamp"]
    end

    it "keeps arguments and results only with capture_content, redacted" do
      config.capture_content = true
      config.redact = ->(text) { text.gsub(/\S+@\S+/, "[email]") }
      AgentTrail.with_context(prompt_version: "v1") do
        tool_call(args: {email: "a@example.com", limit: 3}, result: {status: "sent to a@example.com", at: Time.utc(2026, 1, 1)})
      end
      starting, completed = written.select { |r| r["event_type"].start_with?("TOOL_") }

      expect(starting["content"]["args"]).to eq("email" => "[email]", "limit" => 3)
      expect(completed["content"]["result"]).to eq("status" => "sent to [email]", "at" => "2026-01-01 00:00:00 UTC")
      expect(JSON.generate(written)).to be_a(String)
    end

    it "writes TOOL_ERROR, and lets the error reach the app, when the tool raised" do
      expect { tool_call(raise_error: Timeout::Error.new("upstream slow")) }.to raise_error(Timeout::Error)
      error = written.last

      expect(error).to include("event_type" => "TOOL_ERROR", "status" => "ERROR", "error_message" => "Timeout::Error")
      expect(error["span_id"]).to eq(written.first["span_id"])
    end

    it "writes TOOL_ERROR when the tool handed an error back to the model" do
      tool_call(result: {error: "There is no tool named `lookup`."})

      expect(written.last).to include("event_type" => "TOOL_ERROR", "error_message" => "Error")
    end

    it "names MCP tools and agents used as tools by their origin" do
      # Named stand-ins: the real classes are loaded by the integration specs.
      mcp_tool = Class.new { def self.name = "RubyLLM::MCP::Tool" }
      agent_tool = Class.new { def self.name = "RubyLLM::AgentTool" }
      tool_call(tool: Class.new(mcp_tool).new)
      tool_call(tool: Class.new(agent_tool).new)

      expect(written.values_at(0, 2).map { |r| r["content"]["tool_origin"] }).to eq(%w[MCP SUB_AGENT])
    end

    it "takes the agent from a RubyLLM agent's calls" do
      tool_call(agent_name: "SupportAgent")
      expect(written.map { |r| r["agent"] }.uniq).to eq(["SupportAgent"])
    end
  end

  describe "invocations" do
    def by_type = written.group_by { |r| r["event_type"] }.transform_values(&:first)

    it "writes INVOCATION_STARTING and INVOCATION_COMPLETED around a block that made calls, as their parent" do
      AgentTrail.with_context(session_id: "c-1", prompt_version: "v1") do
        chat
        tool_call
        chat
      end
      rows = by_type
      invocation_span = rows["INVOCATION_STARTING"]["span_id"]

      expect(written.map { |r| r["event_type"] }).to eq(%w[
        LLM_REQUEST LLM_RESPONSE TOOL_STARTING TOOL_COMPLETED LLM_REQUEST LLM_RESPONSE
        INVOCATION_STARTING INVOCATION_COMPLETED
      ])
      expect(rows["INVOCATION_STARTING"]["parent_span_id"]).to be_nil
      expect(rows["INVOCATION_COMPLETED"]["span_id"]).to eq(invocation_span)
      calls = written.reject { |r| r["event_type"].start_with?("INVOCATION_") }
      expect(calls.map { |r| r["parent_span_id"] }.uniq).to eq([invocation_span])
      expect(written.map { |r| r["trace_id"] }.uniq.size).to eq(1)
      expect(written.map { |r| r["session_id"] }.uniq).to eq(["c-1"])
      expect(rows["INVOCATION_STARTING"]["timestamp"]).to be <= rows["LLM_REQUEST"]["timestamp"]
      expect(rows["INVOCATION_COMPLETED"]["latency_ms"]).to include("total_ms")
    end

    it "writes nothing for a block that made no calls" do
      AgentTrail.with_context(session_id: "c-1") { :no_llm }
      expect(written).to be_empty
    end

    it "writes INVOCATION_ERROR when the block raised" do
      expect do
        AgentTrail.with_context(prompt_version: "v1") do
          chat
          raise KeyError, "missing"
        end
      end.to raise_error(KeyError)

      expect(written.last).to include("event_type" => "INVOCATION_ERROR", "status" => "ERROR", "error_message" => "KeyError")
    end

    it "writes one invocation for nested blocks, when the outermost ends" do
      AgentTrail.with_context(session_id: "c-1", prompt_version: "v1") do
        AgentTrail.with_context(user_id: 7) { chat }
        expect(written.map { |r| r["event_type"] }).not_to include("INVOCATION_STARTING")
      end

      expect(written.count { |r| r["event_type"] == "INVOCATION_STARTING" }).to eq(1)
    end

    it "does not make a job's restored context an invocation of its own" do
      payload = AgentTrail.with_context(session_id: "c-1") { AgentTrail::Context.dump }
      AgentTrail::Context.restore(payload) { chat }

      expect(written.map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE])
      expect(written.first["parent_span_id"]).to eq(payload["span_id"])
    end

    it "follows the trace's sampling" do
      config.sample_rate = 0.5
      10.times { AgentTrail.with_context(prompt_version: "v1") { chat } }

      written.group_by { |r| r["trace_id"] }.each_value do |rows|
        expect(rows.map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE INVOCATION_STARTING INVOCATION_COMPLETED])
      end
    end
  end

  describe "token counts and request settings" do
    # RubyLLM 2.2.3's Tokens: input counts only uncached prompt tokens.
    let(:tokens) { Struct.new(:input, :output, :cache_read, :cache_write, :thinking).new(100, 30, 900, 50, 20) }

    def cached_chat
      payload = {model: "m", input_messages: [], tools: %i[lookup_order refund], temperature: 0.2, max_output_tokens: 512}
      ActiveSupport::Notifications.instrument("chat.ruby_llm", payload) { |event| event[:tokens] = tokens }
    end

    it "counts the whole prompt, cache included, as the ADK plugin does" do
      cached_chat
      response = written.last

      expect(response["content"]["usage"]).to eq("prompt" => 1050, "completion" => 30, "total" => 1080)
      expect(response["attributes"]["usage_metadata"]).to eq(
        "prompt_token_count" => 1050, "candidates_token_count" => 30, "total_token_count" => 1080,
        "cached_content_token_count" => 900, "thoughts_token_count" => 20
      )
    end

    it "records the offered tools and the model settings on the request" do
      cached_chat
      expect(written.first["attributes"]).to include(
        "tools" => %w[lookup_order refund], "llm_config" => {"temperature" => 0.2, "max_output_tokens" => 512}
      )
    end

    it "leaves them out when the payload has none" do
      chat
      expect(written.first["attributes"].keys).not_to include("tools", "llm_config")
      expect(written.last["attributes"]["usage_metadata"].keys).not_to include("cached_content_token_count")
    end
  end

  describe "agents" do
    # What RubyLLM 2.2.3's Chat#running_agent instruments around a run of a
    # RubyLLM::Agent; chat is the agent's Chat.
    let!(:agent_subscription) do
      ActiveSupport::Notifications.subscribe("agent.ruby_llm", subscriber.start_listener)
    end

    after { ActiveSupport::Notifications.unsubscribe(agent_subscription) }

    def agent_chat(tools: {})
      RubyLLMFakes::Chat.new(RubyLLMFakes::Model.new("claude-sonnet-5-5"), [message(:system, "You answer billing questions.")], tools)
    end

    def run_agent(name = "BillingAgent", chat: agent_chat, description: "Answers billing questions", &block)
      payload = {agent_name: name, chat: chat, agent_description: description}
      ActiveSupport::Notifications.instrument("agent.ruby_llm", payload) { block&.call }
    end

    def by_type = written.group_by { |r| r["event_type"] }

    it "writes AGENT_STARTING and AGENT_COMPLETED around the run, as the parent of its calls" do
      AgentTrail.with_context(session_id: "c-1", prompt_version: "v1") do
        run_agent do
          chat
          tool_call
        end
      end

      expect(written.map { |r| r["event_type"] }).to eq(%w[
        LLM_REQUEST LLM_RESPONSE TOOL_STARTING TOOL_COMPLETED AGENT_STARTING AGENT_COMPLETED
        INVOCATION_STARTING INVOCATION_COMPLETED
      ])
      starting = by_type["AGENT_STARTING"].first
      invocation = by_type["INVOCATION_STARTING"].first
      expect(starting["parent_span_id"]).to eq(invocation["span_id"])
      expect(by_type["AGENT_COMPLETED"].first["span_id"]).to eq(starting["span_id"])
      calls = written.select { |r| r["event_type"].start_with?("LLM_", "TOOL_") }
      expect(calls.map { |r| r["parent_span_id"] }.uniq).to eq([starting["span_id"]])
      expect(written.map { |r| r["trace_id"] }.uniq.size).to eq(1)
      expect(starting).to include("agent" => "BillingAgent", "session_id" => "c-1", "content" => nil)
      expect(starting["attributes"]).to include("agent_description" => "Answers billing questions",
        "model" => "claude-sonnet-5-5")
      expect(starting["timestamp"]).to be <= by_type["LLM_REQUEST"].first["timestamp"]
      expect(by_type["AGENT_COMPLETED"].first["latency_ms"]).to include("total_ms")
    end

    it "puts a subagent under the agent that ran it, and lists it as a sub agent" do
      agent_tool = Class.new { def self.name = "RubyLLM::AgentTool" }
      tool = Class.new(agent_tool).new
      chat_with_subagent = agent_chat(tools: {research_agent: tool, lookup_order: Object.new})

      run_agent("SupportAgent", chat: chat_with_subagent) do
        run_agent("ResearchAgent") { chat }
      end

      outer = written.find { |r| r["event_type"] == "AGENT_STARTING" && r["agent"] == "SupportAgent" }
      inner = written.find { |r| r["event_type"] == "AGENT_STARTING" && r["agent"] == "ResearchAgent" }
      expect(outer["parent_span_id"]).to be_nil
      expect(outer["attributes"]["sub_agents"]).to eq(["research_agent"])
      expect(inner["parent_span_id"]).to eq(outer["span_id"])
      expect(by_type["LLM_REQUEST"].first["parent_span_id"]).to eq(inner["span_id"])
      expect(written.map { |r| r["trace_id"] }.uniq.size).to eq(1)
    end

    it "makes a run outside with_context a trace of its own, with no invocation rows" do
      run_agent { chat }
      run_agent { chat }

      expect(written.map { |r| r["event_type"] }.uniq).to eq(%w[LLM_REQUEST LLM_RESPONSE AGENT_STARTING AGENT_COMPLETED])
      expect(written.map { |r| r["trace_id"] }.uniq.size).to eq(2)
      expect(written.map { |r| r["invocation_id"] }).to all(start_with("e-"))
    end

    it "puts calls after the run back under the invocation" do
      AgentTrail.with_context(prompt_version: "v1") do
        run_agent { chat }
        chat
      end

      last_call = written.reverse.find { |r| r["event_type"] == "LLM_REQUEST" }
      expect(last_call["parent_span_id"]).to eq(by_type["INVOCATION_STARTING"].first["span_id"])
    end

    it "writes AGENT_ERROR when the run raised" do
      expect { run_agent { raise IOError, "timeout" } }.to raise_error(IOError)

      expect(written.last).to include("event_type" => "AGENT_ERROR", "status" => "ERROR", "error_message" => "IOError")
      expect(AgentTrail::Context.current_run).to be_nil
    end

    it "keeps the instruction only with capture_content" do
      config.capture_content = true
      run_agent
      expect(by_type["AGENT_STARTING"].first["content"]).to eq("text_summary" => "You answer billing questions.")
    end

    it "gives a job enqueued inside the run the agent's span as its parent" do
      payload = nil
      AgentTrail.with_context(session_id: "c-1") { run_agent { payload = AgentTrail::Context.dump } }
      AgentTrail::Context.restore(payload) { chat }

      expect(by_type["LLM_REQUEST"].first["parent_span_id"]).to eq(by_type["AGENT_STARTING"].first["span_id"])
    end

    it "closes the span when recording is off, and records nothing" do
      config.enabled = false
      run_agent { chat }
      config.enabled = true
      chat

      expect(written.map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE])
      expect(written.first["parent_span_id"]).to be_nil
    end

    it "logs and drops the run when the sink fails, and still closes the span" do
      failing = described_class.new(sink: ->(_) { raise IOError, "disk full" }, config: config, logger: Logger.new(log))
      ActiveSupport::Notifications.unsubscribe(agent_subscription)
      sub = ActiveSupport::Notifications.subscribe("agent.ruby_llm", failing.start_listener)

      expect(run_agent { :ok }).to eq(:ok)
      expect(log.string).to include("dropped an agent.ruby_llm event: IOError")
      expect(AgentTrail::Context.current_run).to be_nil
    ensure
      ActiveSupport::Notifications.unsubscribe(sub) if sub
    end

    it "follows the trace's sampling, agent rows included" do
      config.sample_rate = 0.5
      20.times { run_agent { chat } }

      written.group_by { |r| r["trace_id"] }.each_value do |rows|
        expect(rows.map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE AGENT_STARTING AGENT_COMPLETED])
      end
    end
  end

  describe "time to first token" do
    let!(:start_subscription) do
      ActiveSupport::Notifications.subscribe(described_class::START_EVENTS, subscriber.start_listener)
    end

    after { ActiveSupport::Notifications.unsubscribe(start_subscription) }

    # A streamed call: RubyLLM calls the block for each chunk inside the
    # chat.ruby_llm event.
    def streamed_chat(block, first_after: 0.05, chunks: 3)
      ActiveSupport::Notifications.instrument("chat.ruby_llm", model: "m", input_messages: []) do |event|
        sleep first_after
        chunks.times { |i| block.call(RubyLLMFakes::Chunk.new("part #{i}", i)) }
        sleep 0.02
        event[:tokens] = RubyLLMFakes::Tokens.new(10, 3)
      end
    end

    def response_latencies = written.select { |r| r["event_type"] == "LLM_RESPONSE" }.map { |r| r["latency_ms"] }

    it "records how long the first chunk took, for a block made by AgentTrail.stream" do
      seen = []
      streamed_chat(AgentTrail.stream { |chunk| seen << chunk.content })

      latency = response_latencies.first
      expect(latency["time_to_first_token_ms"]).to be_between(45, latency["total_ms"])
      expect(seen).to eq(["part 0", "part 1", "part 2"])
    end

    it "times each call of a tool loop from its own first chunk" do
      block = AgentTrail.stream { |_chunk| }
      streamed_chat(block, first_after: 0.01)
      streamed_chat(block, first_after: 0.08)

      first, second = response_latencies.map { |l| l["time_to_first_token_ms"] }
      expect(first).to be < 45
      expect(second).to be >= 75
    end

    it "leaves it out for a call that was not streamed through AgentTrail.stream" do
      streamed_chat(proc { |_chunk| })
      chat
      expect(response_latencies).to all(satisfy { |l| !l.key?("time_to_first_token_ms") })
    end

    it "does not give a call a chunk that came before it" do
      AgentTrail.stream { |_chunk| }.call(RubyLLMFakes::Chunk.new("stray", 5))
      chat
      expect(response_latencies.first).not_to have_key("time_to_first_token_ms")
    end

    it "drops the mark when recording is off, so the next call does not get it" do
      block = AgentTrail.stream { |_chunk| }
      config.enabled = false
      streamed_chat(block)
      config.enabled = true
      expect(AgentTrail::FirstChunk.take).to be_nil
      expect(Fiber[AgentTrail::FirstChunk::KEY]).to be_nil
    end

    it "passes the block's value through and needs a block" do
      expect(AgentTrail.stream { |chunk| chunk.content.upcase }.call(RubyLLMFakes::Chunk.new("hi", 0))).to eq("HI")
      expect { AgentTrail.stream }.to raise_error(ArgumentError)
    end
  end
end
