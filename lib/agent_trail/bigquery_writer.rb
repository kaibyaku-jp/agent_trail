# frozen_string_literal: true

require "json"
require "logger"

module AgentTrail
  # A sink that streams agent_events rows to BigQuery. Rows wait in a buffer
  # and one background thread sends them in batches with Table#insert
  # (tabledata.insertAll), so the request that made the LLM call never waits
  # for BigQuery, and a failed insert is logged, never raised.
  #
  #   writer = AgentTrail::BigQueryWriter.new
  #   AgentTrail::RubyLLM::Subscriber.subscribe(sink: writer)
  #   at_exit { writer.close }
  #
  # The buffer is bounded by rows and by bytes. While BigQuery is slow or
  # down, rows beyond max_pending_rows or max_pending_bytes are dropped and
  # counted in the log, so an outage costs log rows, not the app's memory.
  # The limits come from the options, else from the configuration, else
  # from DEFAULTS. (The gem's own Table#insert_async queues batches without
  # a limit, which is why this class does not use it.)
  #
  # Each row's event_id goes to BigQuery as its insertId, so a batch the
  # client library resends is stored once (best effort, as BigQuery
  # documents it).
  class BigQueryWriter
    DEFAULTS = {
      max_rows: 500,               # rows per insertAll request
      max_bytes: 5_000_000,        # bytes per request; BigQuery's limit is 10 MB
      interval: 5,                 # seconds a row may wait for a fuller batch
      max_pending_rows: 10_000,    # rows held while BigQuery is slow or down
      max_pending_bytes: 10_000_000, # and their size, as rows with text can be MBs
      timeout: 15,                 # seconds per HTTP request
      retries: 3                   # retries of rate-limit and backend errors
    }.freeze

    ROW_OVERHEAD_BYTES = 100
    DROP_LOG_INTERVAL = 60

    Pending = Struct.new(:row, :insert_id, :bytes)

    def initialize(config: AgentTrail.config, logger: nil, table: nil, **options)
      raise ArgumentError, "AgentTrail.config.dataset_id is required" if table.nil? && config.dataset_id.to_s.empty?
      unknown = options.keys - DEFAULTS.keys
      raise ArgumentError, "unknown option: #{unknown.join(", ")}" unless unknown.empty?

      @config = config
      @logger = logger || Logger.new($stderr, progname: "agent_trail")
      @table = table
      @own_table = table.nil?
      limits = {max_pending_rows: config.max_pending_rows, max_pending_bytes: config.max_pending_bytes}.compact
      @options = DEFAULTS.merge(limits, options)
      @mutex = Mutex.new
      @wakeup = ConditionVariable.new
      @closed = false
      reset_buffer
    end

    # Takes the rows the subscriber built. Returns at once.
    def call(rows)
      return if rows.empty?

      pending = rows.map { |row| prepare(row) }
      @mutex.synchronize do
        if @closed
          count_dropped(pending.size, "the writer is closed")
          return
        end
        reset_buffer if @pid != Process.pid # a forked worker starts empty
        bytes = pending.sum(&:bytes)
        if @buffer.size + pending.size > @options[:max_pending_rows] ||
            @buffered_bytes + bytes > @options[:max_pending_bytes]
          count_dropped(pending.size, "BigQuery is not keeping up")
          return
        end

        @oldest_at ||= monotonic_now
        @buffer.concat(pending)
        @buffered_bytes += bytes
        @thread = start_thread unless @thread&.alive?
        @wakeup.signal if @buffer.size >= @options[:max_rows]
      end
    end

    # Sends what is buffered now instead of at the next interval.
    def flush
      @mutex.synchronize do
        @flush = true
        @wakeup.signal
      end
      self
    end

    # Sends what is buffered and waits up to timeout seconds for it. Rows
    # handed in afterwards are dropped. Call it when the process exits.
    def close(timeout: 10)
      thread = @mutex.synchronize do
        @closed = true
        @wakeup.signal
        @thread if @pid == Process.pid
      end
      if thread && !thread.join(timeout)
        @mutex.synchronize { count_dropped(@buffer.size, "close timed out") unless @buffer.empty? }
        thread.kill
      end
      @mutex.synchronize { log_dropped } # what the last minute counted
      self
    end

    # Rows waiting to be sent. For monitoring and tests.
    def pending_count
      @mutex.synchronize { @buffer.size }
    end

    private

    def reset_buffer
      @buffer = []
      @buffered_bytes = 0
      @table = nil if @own_table # a forked worker must not share the parent's HTTP client
      @oldest_at = nil
      @flush = false
      @thread = nil
      @pid = Process.pid
      @dropped = 0
      @dropped_reason = nil
      @dropped_logged_at = nil
    end

    # The thread starts with empty fiber storage. Ruby would otherwise copy
    # the caller's into it, and the first request's context and agent, with
    # its whole chat, would live as long as the process.
    def start_thread
      Fiber.new(storage: {}) { Thread.new { run } }.resume
    end

    def run
      loop do
        batch = next_batch
        break unless batch

        send_batch(batch)
      end
    rescue => e
      @logger.warn("agent_trail writer stopped: #{e.class}: #{e.message}")
    end

    # Waits until a batch is due and takes it; nil when closed and empty.
    def next_batch
      @mutex.synchronize do
        loop do
          if @buffer.empty?
            return nil if @closed
            @flush = false
            @wakeup.wait(@mutex)
            next
          end

          wait = @options[:interval] - (monotonic_now - @oldest_at)
          break if @closed || @flush || wait <= 0 || @buffer.size >= @options[:max_rows]

          @wakeup.wait(@mutex, wait)
        end

        take_batch
      end
    end

    def take_batch
      bytes = 0
      count = 0
      @buffer.each do |pending|
        break if count == @options[:max_rows]
        break if count.positive? && bytes + pending.bytes > @options[:max_bytes]

        bytes += pending.bytes
        count += 1
      end
      batch = @buffer.shift(count)
      @buffered_bytes -= bytes
      @oldest_at = @buffer.empty? ? nil : monotonic_now
      @flush = false if @buffer.empty?
      batch
    end

    def send_batch(batch)
      response = table.insert(batch.map(&:row), insert_ids: batch.map(&:insert_id))
      report_rejected(response, batch.size) unless response.success?
    rescue => e
      @logger.warn("agent_trail could not write #{batch.size} rows to BigQuery: #{e.class}: #{e.message}")
    ensure
      # Drops counted since the last log line are reported once their minute
      # is up, even if nothing is dropped after them.
      @mutex.synchronize { log_dropped if drop_log_due? }
    end

    # Logs counts and reasons only: the rows may hold prompts and replies.
    def report_rejected(response, total)
      reasons = response.insert_errors.flat_map(&:errors).map { |e| e["message"] }.uniq.first(3)
      @logger.warn("agent_trail: BigQuery rejected #{response.error_count} of #{total} rows: #{reasons.join("; ")}")
    end

    # Called with the mutex held. Logs at most once a minute; rows counted
    # in between are logged by the next batch sent after the minute, or by
    # close.
    def count_dropped(count, reason)
      @dropped += count
      @dropped_reason = reason
      log_dropped if drop_log_due?
    end

    def drop_log_due?
      @dropped.positive? && (@dropped_logged_at.nil? || monotonic_now - @dropped_logged_at >= DROP_LOG_INTERVAL)
    end

    def log_dropped
      return if @dropped.zero?

      @logger.warn("agent_trail dropped #{@dropped} rows: #{@dropped_reason}")
      @dropped = 0
      @dropped_logged_at = monotonic_now
    end

    # BigQuery's insertAll takes a JSON column as a JSON string.
    def prepare(row)
      row = encode(row)
      bytes = size_of(row)
      # A row that would not fit in a request loses its text, keeping its
      # IDs, usage and latency.
      if bytes > @options[:max_bytes]
        row = encode(without_text(row))
        bytes = size_of(row)
      end
      Pending.new(row, row["event_id"], bytes)
    end

    def encode(row)
      Schema::JSON_COLUMNS.each_with_object(row.dup) do |column, out|
        value = out[column]
        out[column] = JSON.generate(value) unless value.nil? || value.is_a?(String)
      end
    end

    def without_text(row)
      content = row["content"] && JSON.parse(row["content"])
      kept = content.is_a?(Hash) ? content.slice("usage") : {}
      row.merge("content" => kept.empty? ? nil : kept, "error_message" => nil, "is_truncated" => true)
    end

    # The row's size in the insertAll request, where a JSON column is a
    # string: its quotes and backslashes are escaped once more.
    def size_of(row)
      JSON.generate(row).bytesize + ROW_OVERHEAD_BYTES
    end

    def table
      @table ||= begin
        require "google/cloud/bigquery"
        Google::Cloud::Bigquery.new(project_id: @config.project_id, credentials: @config.credentials,
          timeout: @options[:timeout], retries: @options[:retries])
          .dataset(@config.dataset_id, skip_lookup: true)
          .table(@config.table_id, skip_lookup: true)
      end
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
