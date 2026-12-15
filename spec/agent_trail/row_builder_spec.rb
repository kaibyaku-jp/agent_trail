# frozen_string_literal: true

require "json"

RSpec.describe AgentTrail::RowBuilder do
  let(:config) do
    AgentTrail::Configuration.new.tap { |c| c.agent_name = "support_bot" }
  end
  let(:context) { {session_id: 123, user_id: 42, prompt_version: "support-v12"} }
  let(:started_at) { Time.utc(2026, 12, 15, 10, 0, 0) }
  let(:call) do
    AgentTrail::LlmCall.new(
      model: "claude-sonnet-5-5",
      started_at: started_at,
      finished_at: started_at + 1.25,
      time_to_first_token_ms: 400,
      system_prompt: "You are a support bot.",
      messages: [{role: :user, content: "Where is my order?"}],
      response_text: "It ships today.",
      input_tokens: 120,
      output_tokens: 30,
      finish_reason: :end_turn
    )
  end

  subject(:rows) { described_class.new(config: config, context: context).rows_for(call) }

  let(:request) { rows.first }
  let(:response) { rows.last }

  it "writes a model call as an LLM_REQUEST row and an LLM_RESPONSE row" do
    expect(rows.map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE])
  end

  it "fills every agent_events column and nothing else" do
    rows.each { |row| expect(row.keys).to eq(AgentTrail::Schema::COLUMNS) }
  end

  it "stamps the request when the call started and the response when it finished" do
    expect(request["timestamp"]).to eq(started_at)
    expect(response["timestamp"]).to eq(started_at + 1.25)
    expect(response["timestamp"]).to be_utc
  end

  it "gives both rows the same trace and span, as the ADK plugin does" do
    expect(request["trace_id"]).to match(/\A\h{32}\z/)
    expect(request["span_id"]).to match(/\A\h{16}\z/)
    expect(response.values_at("trace_id", "span_id", "parent_span_id"))
      .to eq(request.values_at("trace_id", "span_id", "parent_span_id"))
  end

  it "gives each row its own 32-hex event_id" do
    expect(rows.map { |r| r["event_id"] }).to all(match(/\A\h{32}\z/))
    expect(request["event_id"]).not_to eq(response["event_id"])
  end

  it "keeps the trace, parent span and invocation the adapter passes" do
    call.trace_id = "a" * 32
    call.parent_span_id = "b" * 16
    call.invocation_id = "inv-1"

    expect(request.values_at("trace_id", "parent_span_id", "invocation_id")).to eq(["a" * 32, "b" * 16, "inv-1"])
  end

  it "takes the agent from the settings and the session and user from the context, as strings" do
    expect(request.values_at("agent", "session_id", "user_id")).to eq(%w[support_bot 123 42])
  end

  it "records the model, prompt version and schema version in attributes" do
    expect(request["attributes"]).to eq(
      "model" => "claude-sonnet-5-5",
      "prompt_version" => "support-v12",
      "agent_trail" => {"version" => AgentTrail::VERSION, "schema_version" => "2"}
    )
  end

  it "records token usage in both places the ADK plugin does" do
    expect(response["content"]).to eq("usage" => {"prompt" => 120, "completion" => 30, "total" => 150})
    expect(response["attributes"]).to include(
      "model_version" => "claude-sonnet-5-5",
      "usage_metadata" => {"prompt_token_count" => 120, "candidates_token_count" => 30, "total_token_count" => 150},
      "finish_reason" => "end_turn"
    )
  end

  it "writes latency_ms as JSON with total_ms and time_to_first_token_ms" do
    expect(request["latency_ms"]).to be_nil
    expect(response["latency_ms"]).to eq("total_ms" => 1250, "time_to_first_token_ms" => 400)
  end

  it "marks both rows OK" do
    expect(rows.map { |r| r["status"] }).to eq(%w[OK OK])
    expect(rows.map { |r| r["error_message"] }).to eq([nil, nil])
  end

  context "when content capture is off (the default)" do
    it "leaves out the prompt and the response text" do
      expect(request["content"]).to be_nil
      expect(response["content"].keys).to eq(["usage"])
    end
  end

  context "when content capture is on" do
    before { config.capture_content = true }

    it "records the prompt as the ADK plugin does" do
      expect(request["content"]).to eq(
        "system_prompt" => "You are a support bot.",
        "prompt" => [{"role" => "user", "content" => "Where is my order?"}]
      )
    end

    it "records the response text" do
      expect(response["content"]["response"]).to eq("It ships today.")
    end

    it "turns bytes that are not UTF-8 into U+FFFD instead of failing the row" do
      call.response_text = "ok \xE3\x81".b
      call.messages = [{role: :user, content: "Shift_JIS テキスト".encode("Shift_JIS")}]
      config.redact = ->(t) { t.gsub(/[xz]/, "y") }

      expect(response["content"]["response"]).to eq("ok \uFFFD")
      expect(request["content"]["prompt"].first["content"]).to eq("Shift_JIS テキスト")
      expect(JSON.generate(rows)).to be_a(String)
    end

    it "passes every kept text through redact" do
      config.redact = ->(t) { t.gsub("order", "[x]") }
      expect(request["content"]["prompt"].first["content"]).to eq("Where is my [x]?")
    end

    it "cuts text over the limit and sets is_truncated on that row only" do
      call.response_text = "a" * (AgentTrail::Schema::MAX_CONTENT_LENGTH + 1)

      expect(response["content"]["response"]).to end_with("a...[TRUNCATED]")
      expect(response["content"]["response"].length)
        .to eq(AgentTrail::Schema::MAX_CONTENT_LENGTH + AgentTrail::Schema::TRUNCATION_MARK.length)
      expect(response["is_truncated"]).to be(true)
      expect(request["is_truncated"]).to be(false)
    end
  end

  context "when the call failed" do
    before { call.error = RuntimeError.new("rate limited") }

    it "writes LLM_ERROR instead of LLM_RESPONSE, with status ERROR" do
      expect(response).to include(
        "event_type" => "LLM_ERROR",
        "status" => "ERROR",
        "content" => nil,
        "latency_ms" => {"total_ms" => 1250}
      )
      expect(response["span_id"]).to eq(request["span_id"])
    end

    it "keeps only the exception class, since messages often quote user input" do
      call.error = RuntimeError.new("rejected: my card is 4111111111111111")
      expect(response["error_message"]).to eq("RuntimeError")
    end

    it "keeps the message, redacted, when capture_content is on" do
      config.capture_content = true
      config.redact = ->(t) { t.gsub(/\d{12,}/, "[card]") }
      call.error = RuntimeError.new("rejected: my card is 4111111111111111")
      expect(response["error_message"]).to eq("RuntimeError: rejected: my card is [card]")
    end
  end

  context "when the provider reports no tokens and there is no context" do
    let(:context) { {} }

    before do
      call.input_tokens = nil
      call.output_tokens = nil
      call.time_to_first_token_ms = nil
    end

    it "leaves those fields out instead of writing zeros" do
      expect(response["content"]).to be_nil
      expect(response["attributes"]).not_to have_key("usage_metadata")
      expect(response["latency_ms"]).to eq("total_ms" => 1250)
      expect(request.values_at("session_id", "user_id")).to eq([nil, nil])
      expect(request["attributes"]).not_to have_key("prompt_version")
    end
  end

  describe "values the app passes in" do
    let(:binary) { "s-\xFF".b }
    let(:context) { {session_id: binary, user_id: binary, prompt_version: binary} }
    let(:call) do
      AgentTrail::LlmCall.new(model: binary, started_at: started_at, finished_at: started_at + 1, agent: binary,
        input_tokens: 1, output_tokens: 1, llm_config: {"temperature" => Float::NAN})
    end

    it "become valid UTF-8 and JSON in every column, so one row cannot fail a whole insertAll" do
      expect { JSON.generate(rows) }.not_to raise_error
      expect(request.values_at("session_id", "user_id", "agent")).to all(eq("s-\uFFFD"))
      expect(request["attributes"]).to include("prompt_version" => "s-\uFFFD", "model" => "s-\uFFFD",
        "llm_config" => {"temperature" => "NaN"})
    end
  end

  describe "tool arguments and results with capture_content" do
    let(:config) do
      AgentTrail::Configuration.new.tap do |c|
        c.capture_content = true
        c.redact = ->(text) { text.gsub(/\b\d{16}\b/, "[card]").gsub(/\S+@\S+/, "[email]") }
      end
    end
    let(:tool) do
      AgentTrail::ToolCall.new(name: "charge", origin: "LOCAL", started_at: started_at, finished_at: started_at + 1,
        args: {"card" => 4111111111111111, "amount" => 12.5, "a@example.com" => "x"}, result: {"ok" => true})
    end

    it "redacts numbers and hash keys as it does strings, and keeps other numbers as numbers" do
      args = described_class.new(config: config, context: context).tool_rows(tool).first["content"]["args"]

      expect(args).to eq("card" => "[card]", "amount" => 12.5, "[email]" => "x")
    end
  end

  it "reads the current settings and context by default" do
    AgentTrail.configure { |c| c.agent_name = "from_config" }
    rows = AgentTrail.with_context(session_id: "s") { described_class.new.rows_for(call) }
    expect(rows.first.values_at("agent", "session_id")).to eq(%w[from_config s])
  ensure
    AgentTrail.reset_config!
  end
end
