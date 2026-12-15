# frozen_string_literal: true

require "google/cloud/bigquery"
require "stringio"

# Stands in for BigQuery's tabledata.insertAll behind a real AsyncInserter,
# so the gem's own batching and row conversion run in these tests.
module BigQueryFakes
  Response = Google::Apis::BigqueryV2::InsertAllTableDataResponse
  RowErrors = Google::Apis::BigqueryV2::InsertAllTableDataResponse::InsertError
  ErrorProto = Google::Apis::BigqueryV2::ErrorProto

  class Service
    attr_reader :requests
    attr_accessor :reply

    def initialize
      @requests = Queue.new
      @reply = ->(_rows) { Response.new(insert_errors: []) }
    end

    def insert_tabledata_json_rows(dataset_id, table_id, json_rows, insert_ids:, project_id:, **)
      @requests << {dataset_id: dataset_id, table_id: table_id, rows: json_rows, insert_ids: insert_ids}
      reply.call(json_rows)
    end
  end

  class Table < Google::Cloud::Bigquery::Table
    attr_reader :service

    def initialize(service)
      @service = service
    end

    def dataset_id = "analytics"

    def table_id = "agent_events"

    def project_id = "test-project"
  end
end

RSpec.describe AgentTrail::BigQueryWriter do
  let(:service) { BigQueryFakes::Service.new }
  let(:log) { StringIO.new }
  let(:writer) do
    described_class.new(table: BigQueryFakes::Table.new(service), logger: Logger.new(log), interval: 60)
  end

  let(:rows) do
    call = AgentTrail::LlmCall.new(model: "m", started_at: Time.utc(2026, 1, 1), finished_at: Time.utc(2026, 1, 1, 0, 0, 1),
      messages: [], input_tokens: 3, output_tokens: 4)
    AgentTrail::RowBuilder.new(config: AgentTrail::Configuration.new, context: {session_id: "c-1"}).rows_for(call)
  end

  after { writer.close(timeout: 5) }

  def next_request
    Timeout.timeout(5) { service.requests.pop }
  end

  it "sends the rows with their event_ids as insertIds" do
    writer.call(rows)
    writer.flush

    request = next_request
    expect(request).to include(dataset_id: "analytics", table_id: "agent_events")
    expect(request[:insert_ids]).to eq(rows.map { |r| r["event_id"] })
    expect(request[:rows].map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE])
  end

  it "writes the JSON columns as JSON strings and the timestamp as text" do
    writer.call(rows)
    writer.flush

    sent = next_request[:rows].last
    expect(JSON.parse(sent["latency_ms"])).to eq("total_ms" => 1000)
    expect(JSON.parse(sent["attributes"])).to include("model_version" => "m")
    expect(JSON.parse(sent["content"])).to include("usage" => {"prompt" => 3, "completion" => 4, "total" => 7})
    expect(sent["timestamp"]).to eq("2026-01-01 00:00:01.000000+00:00")
    expect(rows.last["latency_ms"]).to eq("total_ms" => 1000)
  end

  it "batches rows until the interval, then sends them together" do
    fast = described_class.new(table: BigQueryFakes::Table.new(service), logger: Logger.new(log), interval: 0.2)
    fast.call(rows)
    fast.call(rows)

    expect(next_request[:rows].size).to eq(4)
  ensure
    fast.close(timeout: 5)
  end

  it "sends what is buffered when closed, and drops rows after that" do
    writer.call(rows)
    writer.close(timeout: 5)

    expect(service.requests.size).to eq(1)
    writer.call(rows)
    expect(service.requests.size).to eq(1)
    expect(log.string).to include("dropped rows written after close")
  end

  it "logs a failed request without raising or logging the rows" do
    service.reply = ->(_rows) { raise Google::Cloud::PermissionDeniedError, "no access" }
    writer.call(rows)
    writer.close(timeout: 5)

    expect(log.string).to include("could not write to BigQuery: Google::Cloud::PermissionDeniedError: no access")
    expect(log.string).not_to include(rows.first["event_id"])
  end

  it "logs the rows BigQuery rejected, with the reasons" do
    service.reply = lambda do |_rows|
      error = BigQueryFakes::ErrorProto.new(reason: "invalid", message: "no such field: foo")
      BigQueryFakes::Response.new(insert_errors: [BigQueryFakes::RowErrors.new(index: 1, errors: [error])])
    end
    writer.call(rows)
    writer.close(timeout: 5)

    expect(log.string).to include("BigQuery rejected 1 of 2 rows: no such field: foo")
  end

  it "starts a new inserter in a forked process" do
    writer.call(rows)
    first = writer.instance_variable_get(:@inserter)
    allow(Process).to receive(:pid).and_return(Process.pid + 1)
    writer.call(rows)

    expect(writer.instance_variable_get(:@inserter)).not_to equal(first)
  end

  it "needs a dataset when it builds the table itself" do
    expect { described_class.new(config: AgentTrail::Configuration.new) }
      .to raise_error(ArgumentError, /dataset_id is required/)
  end
end
