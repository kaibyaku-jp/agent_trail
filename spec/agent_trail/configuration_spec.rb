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
end
