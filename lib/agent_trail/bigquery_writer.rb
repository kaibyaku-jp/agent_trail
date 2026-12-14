# frozen_string_literal: true

require "json"
require "logger"

module AgentTrail
  # A sink that streams agent_events rows to BigQuery with the
  # google-cloud-bigquery gem's insert_async. Rows are batched and sent from
  # a background thread, so the request that made the LLM call never waits
  # for BigQuery, and a failed insert is logged, never raised.
  #
  #   writer = AgentTrail::BigQueryWriter.new
  #   AgentTrail::RubyLLM::Subscriber.subscribe(sink: writer)
  #   at_exit { writer.close }
  #
  # Each row's event_id goes to BigQuery as its insertId, so a batch the
  # client library sends twice is stored once (best effort, as BigQuery
  # documents it).
  class BigQueryWriter
    # Defaults of Table#insert_async, except a shorter interval: a log row
    # should show up in seconds, not after the 10 s the gem waits by default.
    DEFAULT_OPTIONS = {max_rows: 500, max_bytes: 10_000_000, interval: 5, threads: 4}.freeze

    def initialize(config: AgentTrail.config, logger: nil, table: nil, **options)
      raise ArgumentError, "AgentTrail.config.dataset_id is required" if table.nil? && config.dataset_id.to_s.empty?

      @config = config
      @logger = logger || Logger.new($stderr, progname: "agent_trail")
      @table = table
      @options = DEFAULT_OPTIONS.merge(options)
      @mutex = Mutex.new
      @inserter = nil
      @pid = nil
      @closed = false
    end

    # Takes the rows the subscriber built. Returns at once.
    def call(rows)
      return if rows.empty?

      inserter = current_inserter
      return unless inserter

      inserter.insert(rows.map { |row| encode(row) }, insert_ids: rows.map { |row| row["event_id"] })
    end

    # Sends what is buffered now instead of at the next interval.
    def flush
      @mutex.synchronize { @inserter&.flush }
      self
    end

    # Sends what is buffered and waits up to timeout seconds for it. Rows
    # handed in afterwards are dropped. Call it when the process exits.
    def close(timeout: 10)
      inserter = @mutex.synchronize do
        @closed = true
        @inserter
      end
      inserter&.stop&.wait!(timeout)
      self
    end

    private

    def current_inserter
      @mutex.synchronize do
        if @closed
          @logger.warn("agent_trail dropped rows written after close")
          return
        end
        # A forked worker (Puma, Unicorn) cannot use the parent's thread.
        if @inserter.nil? || @pid != Process.pid
          @inserter = table.insert_async(**@options) { |result| report(result) }
          @pid = Process.pid
        end
        @inserter
      end
    end

    def table
      @table ||= begin
        require "google/cloud/bigquery"
        Google::Cloud::Bigquery.new(project_id: @config.project_id)
          .dataset(@config.dataset_id, skip_lookup: true)
          .table(@config.table_id, skip_lookup: true)
      end
    end

    # BigQuery's streaming API takes a JSON column as a JSON string.
    def encode(row)
      Schema::JSON_COLUMNS.each_with_object(row.dup) do |column, out|
        out[column] = JSON.generate(out[column]) unless out[column].nil?
      end
    end

    # Runs on the inserter's thread. Logs counts and reasons only: the rows
    # may hold prompts and replies.
    def report(result)
      if result.error?
        @logger.warn("agent_trail could not write to BigQuery: #{result.error.class}: #{result.error.message}")
      elsif result.error_count.positive?
        reasons = result.insert_errors.flat_map(&:errors).map { |e| e["message"] }.uniq.first(3)
        @logger.warn("agent_trail: BigQuery rejected #{result.error_count} of " \
                     "#{result.insert_count + result.error_count} rows: #{reasons.join("; ")}")
      end
    rescue => e
      @logger.warn("agent_trail could not report a BigQuery insert: #{e.class}: #{e.message}")
    end
  end
end
