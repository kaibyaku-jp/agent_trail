# frozen_string_literal: true

require "google/cloud/bigquery"
require "securerandom"

# Runs only against goccy/bigquery-emulator, e.g.
#
#   bigquery-emulator --project=test-project --dataset=analytics --port=9050
#   BIGQUERY_EMULATOR_HOST=http://localhost:9050/ bundle exec rspec spec/integration
#
# The emulator is not BigQuery: it checks that rows reach a table with the
# agent_events column types, not how BigQuery itself treats them.
RSpec.describe AgentTrail::BigQueryWriter, :emulator do
  before do
    skip "set BIGQUERY_EMULATOR_HOST to run against the emulator" if ENV["BIGQUERY_EMULATOR_HOST"].to_s.empty?
  end

  let(:config) do
    AgentTrail::Configuration.new.tap do |c|
      c.project_id = "test-project"
      c.dataset_id = "analytics"
      c.table_id = "agent_events_#{SecureRandom.hex(4)}"
    end
  end
  let(:bigquery) { Google::Cloud::Bigquery.new(project_id: config.project_id) }
  let(:table) do
    bigquery.dataset(config.dataset_id).create_table(config.table_id) do |t|
      t.schema do |s|
        s.timestamp "timestamp", mode: :required
        s.string "event_id"
        s.string "event_type"
        s.string "agent"
        s.string "session_id"
        s.string "invocation_id"
        s.string "user_id"
        s.string "trace_id"
        s.string "span_id"
        s.string "parent_span_id"
        s.json "content"
        s.json "attributes"
        s.json "latency_ms"
        s.string "status"
        s.string "error_message"
        s.boolean "is_truncated"
        s.record "content_parts", mode: :repeated do |part|
          part.string "mime_type"
          part.string "text"
          part.integer "part_index"
        end
      end
    end
  end

  after { table.delete if ENV["BIGQUERY_EMULATOR_HOST"].to_s != "" }

  it "writes one LLM call as two rows that read back with their values" do
    table
    writer = described_class.new(config: config)
    call = AgentTrail::LlmCall.new(model: "m", started_at: Time.utc(2026, 1, 1), finished_at: Time.utc(2026, 1, 1, 0, 0, 1),
      messages: [], input_tokens: 3, output_tokens: 4, finish_reason: "stop", trace_id: "t" * 32, invocation_id: "e-1")
    rows = AgentTrail::RowBuilder.new(config: config, context: {session_id: "c-1", user_id: 42}).rows_for(call)

    writer.call(rows)
    writer.close(timeout: 10)

    data = bigquery.query("SELECT event_type, session_id, user_id, trace_id, span_id, " \
                          "JSON_VALUE(latency_ms, '$.total_ms') AS total_ms, " \
                          "JSON_VALUE(content, '$.usage.total') AS total_tokens, timestamp " \
                          "FROM `#{config.project_id}.#{config.dataset_id}.#{config.table_id}` ORDER BY timestamp")

    expect(data.map { |r| r[:event_type] }).to eq(%w[LLM_REQUEST LLM_RESPONSE])
    expect(data.map { |r| r[:session_id] }.uniq).to eq(["c-1"])
    expect(data.map { |r| r[:user_id] }.uniq).to eq(["42"])
    expect(data.map { |r| r[:trace_id] }.uniq).to eq(["t" * 32])
    expect(data.map { |r| r[:span_id] }.uniq.size).to eq(1)
    expect(data.last[:total_ms]).to eq("1000")
    expect(data.last[:total_tokens]).to eq("7")
    expect(data.map { |r| r[:timestamp].utc }).to eq([Time.utc(2026, 1, 1), Time.utc(2026, 1, 1, 0, 0, 1)])
  end
end
