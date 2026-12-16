# frozen_string_literal: true

require "openai"
require "stringio"
require "timeout"
require_relative "../support/fake_openai"

# Runs the real openai gem against FakeOpenAI, a local stand-in for the OpenAI
# API, and checks the rows agent_trail builds from what the gem sends and
# returns.
RSpec.describe "agent_trail with the real openai gem" do
  before(:context) do
    @server = FakeOpenAI.new
    AgentTrail::OpenAI.install
  end

  after(:context) do
    @server.stop
    AgentTrail::OpenAI.recorder = nil
  end

  let(:config) do
    AgentTrail::Configuration.new.tap do |c|
      c.agent_name = "support_app"
      c.capture_content = capture_content
    end
  end
  let(:capture_content) { true }
  let(:rows) { [] }
  let(:log) { StringIO.new }
  let(:sink) { ->(written) { rows.concat(written) } }
  # The subscriber writes the INVOCATION_* rows, as AgentTrail.start wires it.
  let!(:subscriptions) { AgentTrail::RubyLLM::Subscriber.subscribe(sink: sink, config: config, logger: Logger.new(log)) }
  let(:client) { OpenAI::Client.new(api_key: "test", base_url: @server.base_url, max_retries: 0) }
  let(:question) { [{role: "user", content: "Was I charged twice?"}] }

  before do
    AgentTrail::OpenAI.recorder = AgentTrail::OpenAI::Recorder.new(sink: sink, config: config, logger: Logger.new(log))
  end

  after { subscriptions.each { |s| ActiveSupport::Notifications.unsubscribe(s) } }

  def ask(messages: question, **params) = client.chat.completions.create(model: "gpt-5", messages: messages, **params)

  def in_context(&) = AgentTrail.with_context(session_id: "s-1", user_id: "u-1", prompt_version: "v1", &)

  def of(type) = rows.find { |r| r["event_type"] == type }

  def types = rows.map { |r| r["event_type"] }

  it "records a chat completion as LLM_REQUEST and LLM_RESPONSE in the block's trace and invocation" do
    completion = in_context { ask(temperature: 0.2, max_completion_tokens: 100) }

    expect(completion.choices.first.message.content).to eq(FakeOpenAI::ANSWER)
    expect(types).to eq(%w[LLM_REQUEST LLM_RESPONSE INVOCATION_STARTING INVOCATION_COMPLETED])
    invocation = of("INVOCATION_STARTING")
    request = of("LLM_REQUEST")
    response = of("LLM_RESPONSE")
    expect(rows.map { |r| r["trace_id"] }.uniq).to eq([invocation["trace_id"]])
    expect(rows.map { |r| r["invocation_id"] }.uniq).to eq([invocation["invocation_id"]])
    expect(request).to include("parent_span_id" => invocation["span_id"], "agent" => "support_app",
      "session_id" => "s-1", "user_id" => "u-1")
    expect(response["span_id"]).to eq(request["span_id"])
    expect(request["attributes"]).to include("model" => "gpt-5", "prompt_version" => "v1",
      "llm_config" => {"temperature" => 0.2, "max_output_tokens" => 100})
    expect(response["content"]["usage"]).to eq("prompt" => 50, "completion" => 7, "total" => 57)
    expect(response["attributes"]).to include("model_version" => "gpt-5", "finish_reason" => "stop",
      "request_id" => FakeOpenAI::REQUEST_ID, "retries" => 0)
    expect(response["attributes"]["usage_metadata"]).to include("cached_content_token_count" => 20,
      "thoughts_token_count" => 3)
  end

  it "keeps the prompt and reply with capture_content" do
    in_context { ask(messages: [{role: "system", content: "You are support."}, *question]) }

    expect(of("LLM_REQUEST")["content"]["prompt"]).to eq([{"role" => "user", "content" => "Was I charged twice?"}])
    expect(of("LLM_RESPONSE")["content"]["response"]).to eq(FakeOpenAI::ANSWER)
  end

  it "keeps only what is new since the model's last answer by default" do
    history = [{role: "user", content: "Hi"}, {role: "assistant", content: "Hello"}, *question]
    in_context { ask(messages: history) }

    expect(of("LLM_REQUEST")["content"]["prompt"]).to eq([{"role" => "user", "content" => "Was I charged twice?"}])
  end

  context "with content_history :full" do
    before { config.content_history = :full }

    it "keeps the system and developer messages as the system prompt, and the whole history" do
      history = [
        {role: "system", content: "You are support."}, {role: "developer", content: "Be brief."},
        {role: "user", content: [{type: "text", text: "Hi"}, {type: "image_url", image_url: {url: "data:image/png;base64,AAAA"}}]},
        {role: "assistant", content: "Hello"}, *question
      ]
      in_context { ask(messages: history) }

      expect(of("LLM_REQUEST")["content"]).to include("system_prompt" => "You are support.\n\nBe brief.")
      expect(of("LLM_REQUEST")["content"]["prompt"]).to eq([
        {"role" => "user", "content" => "Hi\n[image_url]"}, {"role" => "assistant", "content" => "Hello"},
        {"role" => "user", "content" => "Was I charged twice?"}
      ])
    end
  end

  context "without capture_content" do
    let(:capture_content) { false }

    it "keeps no text, only the usage" do
      in_context { ask(messages: [{role: "system", content: "You are support."}, *question]) }

      expect(of("LLM_REQUEST")["content"]).to be_nil
      expect(of("LLM_RESPONSE")["content"]).to eq("usage" => {"prompt" => 50, "completion" => 7, "total" => 57})
    end
  end

  it "keeps the tools offered, and a tool call the model makes, as JSON" do
    tools = [{type: "function", function: {name: "research_agent", parameters: {type: "object", properties: {}}}}]
    in_context { ask(tools: tools) }

    expect(of("LLM_REQUEST")["attributes"]["tools"]).to eq(["research_agent"])
    expect(JSON.parse(of("LLM_RESPONSE")["content"]["response"]))
      .to eq("tool_call" => "research_agent", "arguments" => JSON.generate(task: "Find order 7"))
    expect(of("LLM_RESPONSE")["attributes"]["finish_reason"]).to eq("tool_calls")
  end

  describe "a chat stream" do
    def stream(**params)
      client.chat.completions.stream_raw(model: "gpt-5", messages: question, **params)
    end

    it "is recorded when read to the end, with the time to its first chunk" do
      in_context { stream(stream_options: {include_usage: true}).each { nil } }

      response = of("LLM_RESPONSE")
      expect(response["latency_ms"]["time_to_first_token_ms"]).to be >= FakeOpenAI::FIRST_CHUNK_DELAY * 1000 * 0.9
      expect(response["content"]).to include("response" => FakeOpenAI::ANSWER,
        "usage" => {"prompt" => 50, "completion" => 7, "total" => 57})
      expect(response["attributes"]).to include("finish_reason" => "stop", "request_id" => FakeOpenAI::REQUEST_ID)
      expect(log.string).to be_empty
    end

    it "says once how to get its token counts when the API sent none" do
      in_context { 2.times { stream.each { nil } } }

      expect(of("LLM_RESPONSE")["content"]).not_to have_key("usage")
      expect(log.string.scan("include_usage").size).to eq(1)
    end

    it "keeps the tool calls it streams, as JSON" do
      tools = [{type: "function", function: {name: "research_agent", parameters: {type: "object", properties: {}}}}]
      in_context { stream(tools: tools).each { nil } }

      expect(JSON.parse(of("LLM_RESPONSE")["content"]["response"])).to include("tool_call" => "research_agent")
    end

    it "is recorded when closed unread, or left early" do
      in_context { stream.close }
      in_context { stream.each { break } }

      expect(types.count("LLM_RESPONSE")).to eq(2)
      expect(types).not_to include("LLM_ERROR")
    end

    it "lets an error the app's own block raises through, and does not take it for the call's" do
      expect { in_context { stream.each { raise ArgumentError, "the app's bug" } } }
        .to raise_error(ArgumentError, "the app's bug")

      expect(types).to include("LLM_RESPONSE")
      expect(types).not_to include("LLM_ERROR")
    end

    it "works with the gem's stream helper" do
      in_context { client.chat.completions.stream(model: "gpt-5", messages: question).each { nil } }

      expect(of("LLM_RESPONSE")["content"]["response"]).to eq(FakeOpenAI::ANSWER)
    end
  end

  describe "a stream read after its block" do
    it "is recorded with the block that made it, which writes its INVOCATION rows" do
      made = AgentTrail.with_context(session_id: "s-maker", user_id: "u-maker") do
        client.chat.completions.stream_raw(model: "gpt-5", messages: question)
      end
      expect(types).to eq(%w[INVOCATION_STARTING INVOCATION_COMPLETED])

      AgentTrail.with_context(session_id: "s-reader", user_id: "u-reader") { made.each { nil } }

      expect(of("LLM_RESPONSE")).to include("session_id" => "s-maker", "user_id" => "u-maker",
        "trace_id" => of("INVOCATION_STARTING")["trace_id"])
      expect(rows.map { |r| r["session_id"] }).not_to include("s-reader")
    end
  end

  describe "the Responses API" do
    def respond(**params) = client.responses.create(model: "gpt-5", **params)

    it "records a response with its usage and status" do
      in_context { respond(input: "Was I charged twice?", max_output_tokens: 100) }

      expect(types).to eq(%w[LLM_REQUEST LLM_RESPONSE INVOCATION_STARTING INVOCATION_COMPLETED])
      expect(of("LLM_REQUEST")["attributes"]["llm_config"]).to eq("max_output_tokens" => 100)
      expect(of("LLM_REQUEST")["content"]["prompt"]).to eq([{"role" => "user", "content" => "Was I charged twice?"}])
      response = of("LLM_RESPONSE")
      expect(response["content"]).to include("response" => FakeOpenAI::ANSWER,
        "usage" => {"prompt" => 50, "completion" => 7, "total" => 57})
      expect(response["attributes"]).to include("finish_reason" => "completed", "request_id" => FakeOpenAI::REQUEST_ID)
      expect(response["attributes"]["usage_metadata"]).to include("cached_content_token_count" => 20)
    end

    context "with content_history :full" do
      before { config.content_history = :full }

      it "keeps the instructions as the system prompt, and the function calls sent back" do
        input = [
          {role: "user", content: [{type: "input_text", text: "Was I charged twice?"}]},
          {type: "function_call", call_id: "c1", name: "lookup_order", arguments: "{\"id\":7}"},
          {type: "function_call_output", call_id: "c1", output: "charged twice"}
        ]
        in_context { respond(input: input, instructions: "You are support.") }

        request = of("LLM_REQUEST")
        expect(request["content"]["system_prompt"]).to eq("You are support.")
        expect(request["content"]["prompt"].map { |m| m["role"] }).to eq(%w[user assistant tool])
        expect(request["content"]["prompt"].last["content"]).to eq("charged twice")
      end
    end

    it "keeps why a response stopped short" do
      in_context { client.responses.create(model: "incomplete", input: "Hi") }

      expect(of("LLM_RESPONSE")["attributes"]["finish_reason"]).to eq("max_output_tokens")
    end

    it "records a stream, through the gem's helper, with the time to its first delta" do
      in_context { client.responses.stream(model: "gpt-5", input: "Hi").each { nil } }

      response = of("LLM_RESPONSE")
      expect(response["latency_ms"]["time_to_first_token_ms"]).to be >= FakeOpenAI::FIRST_CHUNK_DELAY * 1000 * 0.9
      expect(response["content"]).to include("response" => FakeOpenAI::ANSWER)
      expect(response["attributes"]["finish_reason"]).to eq("completed")
    end
  end

  describe "the chat tool runner" do
    let(:tools) { [{type: "function", function: {name: "research_agent", parameters: {type: "object", properties: {}}}}] }
    let(:system) { {role: "system", content: "You are a billing assistant."} }

    def run_tools(handler = ->(_args) { "charged twice" }, messages: [system, *question], **params)
      client.chat.completions.run_tools(model: "gpt-5", messages: messages, tools: tools,
        tool_handlers: {"research_agent" => handler}, **params)
    end

    it "records the loop as an agent with its calls and tool runs under it" do
      answer = in_context { run_tools }

      expect(answer.choices.first.message.content).to eq("Your refund is on its way.")
      expect(types).to eq(%w[
        LLM_REQUEST LLM_RESPONSE TOOL_STARTING TOOL_COMPLETED LLM_REQUEST LLM_RESPONSE
        AGENT_STARTING AGENT_COMPLETED INVOCATION_STARTING INVOCATION_COMPLETED
      ])
      invocation = of("INVOCATION_STARTING")
      agent = of("AGENT_STARTING")
      expect(rows.map { |r| r["trace_id"] }.uniq).to eq([invocation["trace_id"]])
      expect(rows.map { |r| r["invocation_id"] }.uniq).to eq([invocation["invocation_id"]])
      expect(agent).to include("parent_span_id" => invocation["span_id"], "agent" => "support_app",
        "session_id" => "s-1", "user_id" => "u-1")
      expect(agent["attributes"]).to include("model" => "gpt-5")
      expect(agent["content"]).to eq("text_summary" => "You are a billing assistant.")
      expect(of("AGENT_COMPLETED")["span_id"]).to eq(agent["span_id"])
      children = rows.select { |r| r["event_type"].start_with?("LLM_", "TOOL_") }
      expect(children.map { |r| r["parent_span_id"] }.uniq).to eq([agent["span_id"]])

      expect(rows.select { |r| r["event_type"] == "LLM_RESPONSE" }.map { |r| r["attributes"]["finish_reason"] })
        .to eq(%w[tool_calls stop])
      expect(of("TOOL_STARTING")["content"]).to eq("tool" => "research_agent", "tool_origin" => "LOCAL",
        "args" => {"task" => "Find order 7"})
      expect(of("TOOL_COMPLETED")["content"]).to eq("tool" => "research_agent", "tool_origin" => "LOCAL",
        "result" => "charged twice")
      expect(of("TOOL_COMPLETED")["latency_ms"]["total_ms"]).to be >= 0
      expect(rows.reverse.find { |r| r["event_type"] == "LLM_REQUEST" }["content"]["prompt"])
        .to eq([{"role" => "tool", "content" => "charged twice"}])
    end

    it "keeps a tool's result as the handler returned it" do
      in_context { run_tools(->(args) { {"order" => 7, "charges" => [12.5, 12.5], "asked" => args["task"]} }) }

      expect(of("TOOL_COMPLETED")["content"]["result"])
        .to eq("order" => 7, "charges" => [12.5, 12.5], "asked" => "Find order 7")
    end

    it "records a tool that raised as TOOL_ERROR and the agent as AGENT_ERROR, and raises as before" do
      failing = ->(_args) { raise KeyError, "order 7 is locked" }
      expect { in_context { run_tools(failing) } }.to raise_error(KeyError, "order 7 is locked")

      expect(types).to eq(%w[
        LLM_REQUEST LLM_RESPONSE TOOL_STARTING TOOL_ERROR AGENT_STARTING AGENT_ERROR
        INVOCATION_STARTING INVOCATION_ERROR
      ])
      expect(of("TOOL_ERROR")).to include("status" => "ERROR", "error_message" => "KeyError: order 7 is locked")
      expect(of("TOOL_ERROR")["content"]).to eq("tool" => "research_agent", "tool_origin" => "LOCAL",
        "args" => {"task" => "Find order 7"})
      expect(of("AGENT_ERROR")).to include("status" => "ERROR", "error_message" => "KeyError: order 7 is locked")
    end

    it "records a loop stopped by max_rounds as AGENT_ERROR" do
      expect { in_context { run_tools(max_rounds: 1) } }
        .to raise_error(OpenAI::Helpers::Chat::ToolRunner::MaxRoundsError)

      expect(types).to eq(%w[LLM_REQUEST LLM_RESPONSE AGENT_STARTING AGENT_ERROR INVOCATION_STARTING
        INVOCATION_ERROR])
      expect(of("AGENT_ERROR")["error_message"]).to start_with("OpenAI::Helpers::Chat::ToolRunner::MaxRoundsError")
    end

    it "puts a call made after the loop back under the invocation" do
      in_context do
        run_tools
        ask
      end

      invocation = of("INVOCATION_STARTING")
      expect(rows.reverse.find { |r| r["event_type"] == "LLM_REQUEST" }["parent_span_id"]).to eq(invocation["span_id"])
    end

    it "makes a loop outside with_context a trace of its own, with the agent at its root" do
      run_tools

      agent = of("AGENT_STARTING")
      expect(agent["parent_span_id"]).to be_nil
      expect(agent["invocation_id"]).to match(/\Ae-/)
      expect(rows.map { |r| r["trace_id"] }.uniq).to eq([agent["trace_id"]])
      expect(rows.reject { |r| r["event_type"].start_with?("AGENT_") }.map { |r| r["parent_span_id"] }.uniq)
        .to eq([agent["span_id"]])
      expect(types).not_to include("INVOCATION_STARTING")
    end

    context "without capture_content" do
      let(:capture_content) { false }

      it "keeps no instruction, arguments, result or error message" do
        expect { in_context { run_tools(->(_args) { raise KeyError, "order 7 is locked" }) } }.to raise_error(KeyError)

        expect(of("AGENT_STARTING")["content"]).to be_nil
        expect(of("TOOL_STARTING")["content"]).to eq("tool" => "research_agent", "tool_origin" => "LOCAL")
        expect(of("TOOL_ERROR")["content"]).to eq("tool" => "research_agent", "tool_origin" => "LOCAL")
        expect(of("TOOL_ERROR")["error_message"]).to eq("KeyError")
        expect(rows.to_s).not_to include("order 7", "billing assistant", "Find order 7")
      end
    end

    it "records nothing, and still runs the loop, when sampled out or disabled" do
      config.sample_rate = 0.0
      expect(in_context { run_tools }.choices.first.message.content).to eq("Your refund is on its way.")
      config.sample_rate = 1.0
      config.enabled = false
      expect(in_context { run_tools }.choices.first.message.content).to eq("Your refund is on its way.")

      expect(rows).to be_empty
    end

    it "runs the loop as before when the sink fails" do
      failing_sink = ->(_rows) { raise "BigQuery is down" }
      AgentTrail::OpenAI.recorder = AgentTrail::OpenAI::Recorder.new(sink: failing_sink, config: config,
        logger: Logger.new(log))

      expect(in_context { run_tools }.choices.first.message.content).to eq("Your refund is on its way.")
      expect(log.string).to include("agent_trail dropped an OpenAI call: RuntimeError")
      expect(log.string).not_to include("BigQuery is down")
    end
  end

  context "when a call fails" do
    it "records LLM_ERROR with the error class and request ID, and raises as before" do
      config.capture_content = false
      expect { in_context { ask(model: "missing") } }.to raise_error(OpenAI::Errors::NotFoundError)

      error = of("LLM_ERROR")
      expect(error["error_message"]).to eq("OpenAI::Errors::NotFoundError")
      expect(error["attributes"]).to include("request_id" => FakeOpenAI::REQUEST_ID)
    end
  end

  it "keeps how many times the client retried, and still calls the app's own on_call_finished" do
    seen = []
    retrying = OpenAI::Client.new(api_key: "test", base_url: @server.base_url, max_retries: 1,
      initial_retry_delay: 0.01, on_call_finished: ->(event) { seen << event.retries_sent })
    in_context { retrying.chat.completions.create(model: "overloaded-once", messages: question) }
    in_context do
      retrying.chat.completions.create(model: "overloaded-once", messages: question,
        request_options: {on_call_finished: ->(event) { seen << [:own, event.retries_sent] }})
    end

    expect(rows.select { |r| r["event_type"] == "LLM_RESPONSE" }.map { |r| r["attributes"]["retries"] }.compact).to all(be >= 0)
    expect(of("LLM_RESPONSE")["attributes"]["retries"]).to eq(1)
    expect(seen).to eq([1, [:own, 1]])
  end

  it "puts a call outside with_context under no parent, in a trace of its own" do
    ask

    expect(types).to eq(%w[LLM_REQUEST LLM_RESPONSE])
    expect(of("LLM_REQUEST")).to include("invocation_id" => nil, "parent_span_id" => nil)
    expect(of("LLM_REQUEST")["trace_id"]).to match(/\A\h{32}\z/)
  end

  it "keeps or drops whole conversations by sample_rate" do
    config.sample_rate = 0.0
    in_context { ask }

    expect(rows).to be_empty
  end

  it "records nothing when disabled" do
    config.enabled = false
    in_context { ask }

    expect(rows).to be_empty
  end

  it "leaves other endpoints alone" do
    embedding = in_context { client.embeddings.create(model: "e", input: "Hi") }

    expect(embedding.data.first.embedding).to eq([0.1])
    expect(rows).to be_empty
  end

  it "never breaks the call when recording fails" do
    AgentTrail::OpenAI.recorder = AgentTrail::OpenAI::Recorder.new(sink: ->(_) { raise IOError, "disk full" },
      config: config, logger: Logger.new(log))

    expect(in_context { ask }.choices.first.message.content).to eq(FakeOpenAI::ANSWER)
    expect(in_context { client.chat.completions.stream_raw(model: "gpt-5", messages: question).map(&:id) }).not_to be_empty
    expect(log.string).to include("agent_trail dropped an OpenAI call: IOError")
    expect(log.string).not_to include("disk full")
  end

  it "records a call stopped by a timeout as an error, and raises it as before" do
    expect { in_context { Timeout.timeout(0.3) { ask(model: "slow") } } }.to raise_error(Timeout::Error)

    expect(types).to include("LLM_REQUEST", "LLM_ERROR")
  end

  it "records a stream stopped by a timeout while it waits for the API as an error" do
    made = in_context { client.chat.completions.stream_raw(model: "gpt-5", messages: question) }
    expect { Timeout.timeout(0.05) { made.each { nil } } }.to raise_error(Timeout::Error)

    expect(types).to include("LLM_ERROR")
    expect(types).not_to include("LLM_RESPONSE")
  end

  it "leaves a request the gem turns down before sending to the gem, recording nothing" do
    expect { in_context { ask(request_options: {on_call_finished: "not callable"}) } }
      .to raise_error(ArgumentError, /on_call_finished/)
    expect { in_context { ask(request_options: {bogus: 1}) } }.to raise_error(ArgumentError)

    expect(types).not_to include("LLM_RESPONSE", "LLM_ERROR")
  end

  it "times the first token, not a first chunk that holds only the role" do
    in_context { client.chat.completions.stream_raw(model: "role-first", messages: question).each { nil } }

    expect(of("LLM_RESPONSE")["latency_ms"]["time_to_first_token_ms"])
      .to be >= (FakeOpenAI::FIRST_CHUNK_DELAY + FakeOpenAI::ROLE_GAP) * 1000 * 0.9
  end

  it "keeps only the first choice of a stream asked for several" do
    in_context { client.chat.completions.stream_raw(model: "gpt-5", messages: question, n: 2).each { nil } }

    expect(of("LLM_RESPONSE")["content"]["response"]).to eq(FakeOpenAI::ANSWER)
    expect(of("LLM_RESPONSE")["attributes"]["finish_reason"]).to eq("stop")
  end

  it "lets go of the request once a stream is recorded, however long the app keeps the stream" do
    watched = ObjectSpace::WeakMap.new
    made = stream_with_watched_prompt(watched)
    made.each { nil }
    GC.start(full_mark: true, immediate_sweep: true)

    expect(types).to include("LLM_RESPONSE")
    expect(watched.key?(:prompt)).to be(false)
    expect(made).to be_a(OpenAI::Internal::Type::BaseStream)
  end

  # In a method of its own, so no local variable of the example holds the prompt.
  def stream_with_watched_prompt(watched)
    prompt = "x" * 100_000
    watched[:prompt] = prompt
    in_context { client.chat.completions.stream_raw(model: "gpt-5", messages: [{role: "user", content: prompt}]) }
  end

  it "puts itself in front of the client once, however often it is installed" do
    3.times { AgentTrail::OpenAI.install }

    expect(OpenAI::Client.ancestors.count(AgentTrail::OpenAI::ClientPatch)).to eq(1)
  end
end
