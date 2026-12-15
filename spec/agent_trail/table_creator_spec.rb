# frozen_string_literal: true

require "google/cloud/bigquery"

RSpec.describe AgentTrail::TableCreator do
  let(:config) do
    AgentTrail::Configuration.new.tap do |c|
      c.project_id = "test-project"
      c.dataset_id = "analytics"
    end
  end

  def fields_of(gapi_fields)
    gapi_fields.map do |f|
      [f.name, f.type, f.mode, (fields_of(f.fields) if f.fields&.any?)].compact
    end
  end

  describe "#define" do
    let(:gapi) do
      updater = Google::Cloud::Bigquery::Table::Updater.new(Google::Apis::BigqueryV2::Table.new)
      described_class.new(config: config).define(updater)
      updater.to_gapi
    end

    it "uses the plugin's columns, in its order" do
      expect(fields_of(gapi.schema.fields)).to eq(AgentTrail::Schema::FIELDS)
    end

    it "partitions by day on timestamp and clusters like the plugin" do
      expect(gapi.time_partitioning.type).to eq("DAY")
      expect(gapi.time_partitioning.field).to eq("timestamp")
      expect(gapi.clustering.fields).to eq(%w[event_type agent user_id])
      expect(gapi.labels).to eq("adk_schema_version" => "2")
    end
  end

  it "has a column definition for every column a row has" do
    expect(AgentTrail::Schema::FIELDS.map(&:first)).to match_array(AgentTrail::Schema::COLUMNS)
  end

  describe "#create" do
    let(:dataset) { instance_double(Google::Cloud::Bigquery::Dataset) }
    let(:bigquery) { instance_double(Google::Cloud::Bigquery::Project, project_id: "test-project") }
    let(:creator) { described_class.new(config: config, bigquery: bigquery) }

    before { allow(bigquery).to receive(:dataset).with("analytics").and_return(dataset) }

    it "creates the table when it is missing" do
      allow(dataset).to receive(:table).with("agent_events").and_return(nil)
      expect(dataset).to receive(:create_table).with("agent_events")

      expect(creator.create).to eq(:created)
    end

    it "leaves an existing table alone" do
      allow(dataset).to receive(:table).with("agent_events").and_return(instance_double(Google::Cloud::Bigquery::Table))
      expect(dataset).not_to receive(:create_table)

      expect(creator.create).to eq(:exists)
    end

    it "treats losing a race to create the table as exists" do
      allow(dataset).to receive(:table).and_return(nil)
      allow(dataset).to receive(:create_table).and_raise(Google::Cloud::AlreadyExistsError)

      expect(creator.create).to eq(:exists)
    end

    it "says how to create a missing dataset" do
      allow(bigquery).to receive(:dataset).with("analytics").and_return(nil)

      expect { creator.create }.to raise_error(AgentTrail::TableCreator::DatasetNotFound, /bq mk --dataset/)
    end

    it "names the table" do
      expect(creator.full_table_id).to eq("test-project.analytics.agent_events")
    end
  end
end
