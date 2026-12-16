# frozen_string_literal: true

RSpec.describe AgentTrail::Configuration do
  subject(:config) { described_class.new }

  it "keeps content out of the log by default" do
    expect(config.capture_content).to be(false)
  end

  it "writes to the table name the official plugins use" do
    expect(config.table_id).to eq("agent_events")
  end

  it "records every event and is enabled by default" do
    expect(config).to have_attributes(sample_rate: 1.0, enabled: true, redact: nil)
  end

  describe "#sample_rate=" do
    it "takes a number from 0 to 1" do
      config.sample_rate = 0.25
      expect(config.sample_rate).to eq(0.25)
    end

    it "stores whole numbers as floats" do
      config.sample_rate = 0
      expect(config.sample_rate).to eql(0.0)
    end

    [-0.1, 1.5, "0.5", nil].each do |rate|
      it "rejects #{rate.inspect}" do
        expect { config.sample_rate = rate }.to raise_error(ArgumentError, /sample_rate/)
      end
    end
  end

  describe "#content_history=" do
    it "defaults to :latest and accepts :full" do
      expect(config.content_history).to eq(:latest)
      config.content_history = :full
      expect(config.content_history).to eq(:full)
    end

    it "rejects anything else" do
      expect { config.content_history = "full" }.to raise_error(ArgumentError, /content_history/)
    end
  end

  describe "buffer limits" do
    it "are nil by default, for the writer's own" do
      expect(config).to have_attributes(max_pending_rows: nil, max_pending_bytes: nil)
    end

    it "take positive integers, and nil back" do
      config.max_pending_rows = 2_000
      config.max_pending_bytes = 5_000_000
      expect(config).to have_attributes(max_pending_rows: 2_000, max_pending_bytes: 5_000_000)

      config.max_pending_bytes = nil
      expect(config.max_pending_bytes).to be_nil
    end

    [0, -1, 1.5, "100"].each do |value|
      it "reject #{value.inspect}" do
        expect { config.max_pending_rows = value }.to raise_error(ArgumentError, /max_pending_rows/)
        expect { config.max_pending_bytes = value }.to raise_error(ArgumentError, /max_pending_bytes/)
      end
    end
  end

  describe "#credentials" do
    let(:config) do
      described_class.new.tap do |c|
        c.project_id = "p"
        c.dataset_id = "analytics"
        c.credentials = credentials
      end
    end
    let(:credentials) { Object.new }
    let(:bigquery) { double("bigquery", project_id: "p") }

    before do
      require "google/cloud/bigquery"
      allow(Google::Cloud::Bigquery).to receive(:new).and_return(bigquery)
    end

    it "is nil by default, for Application Default Credentials" do
      expect(described_class.new.credentials).to be_nil
    end

    it "reaches the BigQuery client of the writer and of the table creator" do
      allow(bigquery).to receive_message_chain(:dataset, :table)
      writer = AgentTrail::BigQueryWriter.new(config: config, logger: Logger.new(File::NULL))
      writer.send(:table)
      AgentTrail::TableCreator.new(config: config).full_table_id

      expect(Google::Cloud::Bigquery).to have_received(:new).with(hash_including(credentials: credentials)).twice
    ensure
      writer&.close(timeout: 1)
    end
  end
end
