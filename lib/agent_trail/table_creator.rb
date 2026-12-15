# frozen_string_literal: true

module AgentTrail
  # Creates the agent_events table the way the official plugin does, so the
  # plugin's views and SQL work on it. An existing table is left as it is.
  # The dataset has to exist: its location is a choice this gem won't make.
  class TableCreator
    class DatasetNotFound < Error; end

    def initialize(config: AgentTrail.config, bigquery: nil)
      @config = config
      @bigquery = bigquery
    end

    # Returns :created, or :exists when the table is already there.
    def create
      dataset = bigquery.dataset(@config.dataset_id)
      unless dataset
        raise DatasetNotFound, "dataset #{@config.dataset_id} not found in project #{bigquery.project_id}; " \
                               "create it first, e.g. bq mk --dataset --location=US #{bigquery.project_id}:#{@config.dataset_id}"
      end
      return :exists if dataset.table(@config.table_id)

      dataset.create_table(@config.table_id) { |table| define(table) }
      :created
    rescue Google::Cloud::AlreadyExistsError
      :exists
    end

    def full_table_id
      "#{bigquery.project_id}.#{@config.dataset_id}.#{@config.table_id}"
    end

    # Fills in a Table::Updater. Public so the definition can be checked
    # without calling BigQuery.
    def define(table)
      table.time_partitioning_type = "DAY"
      table.time_partitioning_field = Schema::PARTITION_FIELD
      table.clustering_fields = Schema::CLUSTERING_FIELDS
      table.labels = Schema::LABELS
      table.schema { |schema| add_fields(schema, Schema::FIELDS) }
    end

    private

    def bigquery
      @bigquery ||= begin
        raise ArgumentError, "AgentTrail.config.dataset_id is required" if @config.dataset_id.to_s.empty?

        require "google/cloud/bigquery"
        Google::Cloud::Bigquery.new(project_id: @config.project_id, credentials: @config.credentials)
      end
    end

    def add_fields(schema, fields)
      fields.each do |name, type, mode, children|
        mode = mode.downcase.to_sym
        if type == "RECORD"
          schema.record(name, mode: mode) { |record| add_fields(record, children) }
        else
          schema.public_send(type.downcase, name, mode: mode)
        end
      end
    end
  end
end
