# frozen_string_literal: true

require "securerandom"
require_relative "../support/real_bigquery"

# Runs only against real BigQuery; spec/support/real_bigquery.rb says what to
# set up.
RSpec.describe "agent_trail against real BigQuery", :bigquery do
  include_context "real BigQuery"

  def rows_where(sql_condition)
    owner.query("SELECT * FROM `#{project}.#{dataset_id}.#{table_id}` WHERE #{sql_condition} ORDER BY timestamp, event_type")
  end

  it "records a conversation as the writer, with only tables.updateData and tables.get" do
    trace_id = nil

    record do
      AgentTrail.with_context(session_id: "spec-#{SecureRandom.hex(4)}", user_id: "u-1", prompt_version: "spec-v1") do
        trace_id = AgentTrail::Context.current_run.trace_id
        ActiveSupport::Notifications.instrument("chat.ruby_llm", model: "m", input_messages: []) do |event|
          event[:tokens] = Struct.new(:input, :output).new(12, 3)
        end
        ActiveSupport::Notifications.instrument("tool_call.ruby_llm", tool_name: "lookup", tool_arguments: {}) do |event|
          event[:result] = "ok"
        end
      end
    end

    rows = rows_where("trace_id = '#{trace_id}'").to_a
    expect(rows.map { |r| r[:event_type] }).to contain_exactly(
      "LLM_REQUEST", "LLM_RESPONSE", "TOOL_STARTING", "TOOL_COMPLETED", "INVOCATION_STARTING", "INVOCATION_COMPLETED"
    )
    invocation_span = rows.find { |r| r[:event_type] == "INVOCATION_STARTING" }[:span_id]
    expect(rows.reject { |r| r[:event_type].start_with?("INVOCATION_") }.map { |r| r[:parent_span_id] }.uniq)
      .to eq([invocation_span])
    response = rows.find { |r| r[:event_type] == "LLM_RESPONSE" }
    expect(response[:content]).to include("usage")
  end

  it "does not let the writer read the table" do
    expect { writer_bigquery.query("SELECT 1 FROM `#{project}.#{dataset_id}.#{table_id}` LIMIT 1") }
      .to raise_error(Google::Cloud::PermissionDeniedError)
    expect { writer_table.data(max: 1).to_a }.to raise_error(Google::Cloud::PermissionDeniedError)
  end

  it "stores a row sent twice once, by its insertId" do
    call = AgentTrail::LlmCall.new(model: "m", started_at: Time.now - 1, finished_at: Time.now, input_tokens: 1,
      output_tokens: 1, trace_id: SecureRandom.hex(16))
    rows = AgentTrail::RowBuilder.new(config: config, context: {}).rows_for(call)
    2.times do
      writer = AgentTrail::BigQueryWriter.new(config: config, table: writer_table, logger: Logger.new(log))
      writer.call(rows)
      writer.close(timeout: 30)
    end

    counts = rows_where("trace_id = '#{call.trace_id}'").map { |r| r[:event_id] }.tally
    expect(counts).to eq(rows.to_h { |r| [r["event_id"], 1] })
  end
end
