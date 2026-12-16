# frozen_string_literal: true

require "google/cloud/bigquery"
require "stringio"

# Stands in for BigQuery's tabledata.insertAll behind a real Table#insert,
# so the gem's own row conversion and response handling run in these tests.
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

    def insert_tabledata(dataset_id, table_id, rows, insert_ids:, project_id:, **)
      json_rows = rows.map { |row| Google::Cloud::Bigquery::Convert.to_json_row(row) }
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
  let(:options) { {interval: 60} }
  let(:writer) { described_class.new(table: BigQueryFakes::Table.new(service), logger: Logger.new(log), **options) }

  let(:rows) { rows_for }

  def rows_for(response_text: nil)
    config = AgentTrail::Configuration.new.tap { |c| c.capture_content = !response_text.nil? }
    call = AgentTrail::LlmCall.new(model: "m", started_at: Time.utc(2026, 1, 1), finished_at: Time.utc(2026, 1, 1, 0, 0, 1),
      messages: [], input_tokens: 3, output_tokens: 4, response_text: response_text)
    AgentTrail::RowBuilder.new(config: config, context: {session_id: "c-1"}).rows_for(call)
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

  context "with a short interval" do
    let(:options) { {interval: 0.2} }

    it "batches rows until the interval, then sends them together" do
      writer.call(rows)
      writer.call(rows)

      expect(next_request[:rows].size).to eq(4)
    end
  end

  context "with small batches" do
    let(:options) { {interval: 60, max_rows: 3} }

    it "sends a batch as soon as it is full, without waiting for the interval" do
      writer.call(rows)
      writer.call(rows)

      expect(next_request[:rows].size).to eq(3)
      writer.flush
      expect(next_request[:rows].size).to eq(1)
    end
  end

  context "with a byte limit per request" do
    let(:options) { {interval: 60, max_bytes: 2_000} }

    it "splits batches so a request stays under it" do
      3.times { writer.call(rows_for(response_text: "y" * 500)) }
      writer.close(timeout: 5)

      sizes = Array.new(service.requests.size) { service.requests.pop[:rows].size }
      expect(sizes.sum).to eq(6)
      expect(sizes.size).to be > 1
    end
  end

  it "sends what is buffered when closed, and drops rows after that" do
    writer.call(rows)
    writer.close(timeout: 5)

    expect(service.requests.size).to eq(1)
    writer.call(rows)
    expect(service.requests.size).to eq(1)
    expect(log.string).to include("dropped 2 rows: the writer is closed")
  end

  context "while BigQuery is not answering" do
    let(:options) { {interval: 0, max_pending_rows: 10} }
    let(:gate) { Queue.new }

    before do
      service.reply = lambda do |_rows|
        gate.pop
        BigQueryFakes::Response.new(insert_errors: [])
      end
    end

    it "holds at most max_pending_rows and drops the rest, logging the count once a minute" do
      writer.call(rows)
      next_request # the sender thread is now stuck in BigQuery
      20.times { writer.call(rows) }

      expect(writer.pending_count).to eq(10)
      expect(log.string.scan("dropped").size).to eq(1)
      expect(log.string).to include("dropped 2 rows: BigQuery is not keeping up")
    ensure
      30.times { gate << :go }
    end

    context "with a byte limit on the buffer" do
      let(:options) { {interval: 0, max_pending_bytes: 50_000} }

      it "drops rows once the waiting rows reach it" do
        writer.call(rows)
        next_request
        20.times { writer.call(rows_for(response_text: "y" * 10_000)) }

        expect(writer.pending_count).to be_between(2, 10)
        expect(log.string).to include("BigQuery is not keeping up")
      ensure
        30.times { gate << :go }
      end
    end

    context "with the limits set in the configuration" do
      let(:config) { AgentTrail::Configuration.new.tap { |c| c.max_pending_rows = 6 } }
      let(:options) { {interval: 0} }
      let(:writer) do
        described_class.new(config: config, table: BigQueryFakes::Table.new(service), logger: Logger.new(log), **options)
      end

      it "holds at most that many rows" do
        writer.call(rows)
        next_request
        20.times { writer.call(rows) }

        expect(writer.pending_count).to eq(6)
      ensure
        30.times { gate << :go }
      end

      context "and given as an option" do
        let(:options) { {interval: 0, max_pending_rows: 4} }

        it "uses the option" do
          writer.call(rows)
          next_request
          20.times { writer.call(rows) }

          expect(writer.pending_count).to eq(4)
        ensure
          30.times { gate << :go }
        end
      end
    end

    it "holds at most 10 MB of rows by default" do
      big = described_class.new(table: BigQueryFakes::Table.new(service), logger: Logger.new(log), interval: 0)
      big.call(rows)
      next_request
      50.times { big.call(rows_for(response_text: "y" * 500_000)) }

      expect(big.pending_count).to be_between(36, 40)
    ensure
      60.times { gate << :go }
      big&.close(timeout: 5)
    end

    it "logs on close the rows dropped since the last log line" do
      writer.call(rows)
      next_request
      20.times { writer.call(rows) }
      30.times { gate << :go }
      writer.close(timeout: 5)

      expect(log.string.scan(/dropped (\d+) rows/).flatten.sum(&:to_i)).to eq(30)
    end

    it "gives up on close after the timeout and says how many rows were lost" do
      writer.call(rows)
      next_request
      writer.call(rows)
      writer.close(timeout: 0.1)

      expect(log.string).to include("dropped 2 rows: close timed out")
    end
  end

  it "sends from a thread that does not hold the first caller's fiber storage" do
    Fiber[:agent_trail_spec_probe] = "first request"
    seen = Queue.new
    service.reply = lambda do |_rows|
      seen << Fiber[:agent_trail_spec_probe]
      BigQueryFakes::Response.new(insert_errors: [])
    end
    writer.call(rows)
    writer.flush

    expect(seen.pop).to be_nil
  ensure
    Fiber[:agent_trail_spec_probe] = nil
  end

  it "sizes a row as the request carries it, with JSON columns escaped again" do
    quoted = Array.new(2) { rows_for(response_text: '"' * 1_500) }.flatten # each reply about 6 KB once escaped twice
    writer = described_class.new(table: BigQueryFakes::Table.new(service), logger: Logger.new(log), max_bytes: 10_000)
    writer.call(quoted)
    writer.close(timeout: 5)

    sizes = Array.new(service.requests.size) { JSON.generate(service.requests.pop[:rows]).bytesize }
    expect(sizes.size).to be > 1
    expect(sizes).to all(be <= 10_000)
  end

  it "keeps a row too big for one request, without its text" do
    writer = described_class.new(table: BigQueryFakes::Table.new(service), logger: Logger.new(log), max_bytes: 10_000)
    big = rows_for(response_text: "y" * 20_000)
    writer.call(big)
    writer.flush

    sent = next_request[:rows].last
    expect(JSON.parse(sent["content"])).to eq("usage" => {"prompt" => 3, "completion" => 4, "total" => 7})
    expect(sent["is_truncated"]).to be(true)
    expect(sent["event_id"]).to eq(big.last["event_id"])
  ensure
    writer.close(timeout: 5)
  end

  it "logs a failed request without raising or logging the rows" do
    service.reply = ->(_rows) { raise Google::Cloud::PermissionDeniedError, "no access" }
    writer.call(rows)
    writer.close(timeout: 5)

    expect(log.string).to include("could not write 2 rows to BigQuery: Google::Cloud::PermissionDeniedError: no access")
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

  it "starts empty, with its own thread, in a forked process" do
    writer.call(rows)
    parent_thread = writer.instance_variable_get(:@thread)
    allow(Process).to receive(:pid).and_return(Process.pid + 1)
    writer.call(rows)

    expect(writer.pending_count).to eq(2)
    expect(writer.instance_variable_get(:@thread)).not_to equal(parent_thread)
  end

  it "rejects options it does not know" do
    expect { described_class.new(table: Object.new, max_row: 1) }.to raise_error(ArgumentError, /unknown option: max_row/)
  end

  it "needs a dataset when it builds the table itself" do
    expect { described_class.new(config: AgentTrail::Configuration.new) }
      .to raise_error(ArgumentError, /dataset_id is required/)
  end
end
