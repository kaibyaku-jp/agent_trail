# frozen_string_literal: true

# Measures what agent_trail costs an app:
#
#   overhead  time the app's thread spends in agent_trail per conversation
#   outage_*  memory held while BigQuery hangs, and the cost of a dropped row
#   shutdown  how long close takes when BigQuery is healthy and when it hangs
#
# The real RubyLLM gem talks to FakeOpenAI, the local stand-in the specs use,
# and the writer sends to a fake table, so nothing leaves the machine. Run
# all parts, each in a fresh process, or one by name:
#
#   bundle exec ruby bench/run.rb
#   bundle exec ruby bench/run.rb outage_replies

require "bundler/setup"
require "agent_trail"
require "ruby_llm"
require "delegate"
require "logger"
require "stringio"
require_relative "../spec/support/fake_openai"

module Bench
  PARTS = %w[overhead outage_rows outage_replies shutdown bigquery].freeze

  module_function

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def rss_mb
    GC.start
    `ps -o rss= -p #{Process.pid}`.to_i / 1024.0
  end

  def median(values) = values.sort[values.size / 2]

  def report(label, value) = puts(format("  %-52s %s", label, value))

  # Stands in for the BigQuery table. insert takes latency seconds, or never
  # returns while hung.
  class FakeTable
    Response = Struct.new(:success?)

    attr_reader :rows

    def initialize(latency: 0)
      @latency = latency
      @rows = 0
      @gate = Queue.new
      @hung = false
    end

    def hang! = (@hung = true)

    def insert(rows, insert_ids:)
      @gate.pop if @hung
      sleep @latency if @latency.positive?
      @rows += rows.size
      Response.new(true)
    end
  end

  # Time spent inside agent_trail on the thread that made the LLM call.
  # Nested calls (a listener's finish calling agent_finished) count once.
  module Clock
    @total = 0.0

    class << self
      attr_accessor :total

      def measure
        return yield if Thread.current[:bench_depth].to_i.positive?

        Thread.current[:bench_depth] = 1
        started = Bench.now
        begin
          yield
        ensure
          @total += Bench.now - started
          Thread.current[:bench_depth] = 0
        end
      end

      # Keeps each method's arity: ActiveSupport::Notifications picks how
      # to call a subscriber by the arity of its call.
      def wrap(klass, *names)
        klass.prepend(Module.new do
          names.each do |name|
            if klass.instance_method(name).arity == 1
              define_method(name) { |arg| Clock.measure { super(arg) } }
            else
              define_method(name) { |*args| Clock.measure { super(*args) } }
            end
          end
        end)
      end
    end
  end

  CONTEXT = -> {
    RubyLLM.context do |c|
      c.openai_api_key = "test"
      c.openai_api_base = Bench.server.base_url
      c.openai_protocol = :chat_completions
      c.instrumenter = ActiveSupport::Notifications
    end
  }

  class << self
    attr_accessor :server
  end

  class ResearchAgent < RubyLLM::Agent
    model "gpt-4o-mini", provider: :openai
    context CONTEXT
    description "Looks up orders"
    instructions "You research orders."
  end

  class SupportAgent < RubyLLM::Agent
    model "gpt-4o-mini", provider: :openai
    context CONTEXT
    description "Answers customers"
    instructions "You are a support agent. " * 40
    tools ResearchAgent
  end

  def config(capture_content: false, content_history: :latest)
    AgentTrail::Configuration.new.tap do |c|
      c.agent_name = "bench"
      c.dataset_id = "bench"
      c.capture_content = capture_content
      c.content_history = content_history
    end
  end

  # One conversation turn through an agent with a sub-agent: two model
  # calls in the agent, one in the sub-agent, one tool call; 14 rows.
  def agent_turn
    AgentTrail.with_context(session_id: "s-1", user_id: "u-1", prompt_version: "v1") do
      SupportAgent.new.ask("I was charged twice for order 7")
    end
  end

  # One model call at the end of a 40-message conversation of about 1 KB a
  # message; 4 rows.
  def long_chat_turn
    chat = RubyLLM.chat(model: "gpt-4o-mini", provider: :openai, context: CONTEXT.call)
    chat.with_instructions("You are a support agent.")
    20.times do |i|
      chat.add_message(role: :user, content: "Question #{i}: " + "my order is late. " * 55)
      chat.add_message(role: :assistant, content: "Answer #{i}: " + "it ships tomorrow. " * 55)
    end
    AgentTrail.with_context(session_id: "s-1", user_id: "u-1", prompt_version: "v1") do
      chat.ask("And order 7?")
    end
  end

  def subscribe(config, sink)
    AgentTrail::RubyLLM::Subscriber.subscribe(sink: sink, config: config, logger: Logger.new(File::NULL))
  end

  def unsubscribe(subscriptions)
    subscriptions.each { |s| ActiveSupport::Notifications.unsubscribe(s) }
  end

  def overhead
    Clock.wrap(AgentTrail::RubyLLM::Subscriber, :call, :agent_started, :agent_finished)
    Clock.wrap(AgentTrail::RubyLLM::Subscriber::StartListener, :start, :finish)
    self.server = FakeOpenAI.new
    puts "overhead: app-thread time in agent_trail, the writer included (#{RUBY_DESCRIPTION})"

    scenarios = {
      "agent turn, 14 rows, metadata only" => [config, :agent_turn],
      "agent turn, 14 rows, capture_content" => [config(capture_content: true), :agent_turn],
      "40-message chat, 4 rows, capture_content :latest" => [config(capture_content: true), :long_chat_turn],
      "40-message chat, 4 rows, capture_content :full" =>
        [config(capture_content: true, content_history: :full), :long_chat_turn]
    }
    scenarios.each do |label, (config, turn)|
      table = FakeTable.new
      writer = AgentTrail::BigQueryWriter.new(config: config, table: table, logger: Logger.new(File::NULL))
      subscriptions = subscribe(config, writer)
      20.times { send(turn) } # warm up
      Clock.total = 0.0
      turns = 300
      turns.times { send(turn) }
      per_turn = Clock.total / turns
      unsubscribe(subscriptions)
      writer.close
      report(label, format("%.3f ms a turn", per_turn * 1000))
    end

    # The same turns with and without agent_trail, in alternating rounds.
    # The fake server answers in about a millisecond; a real model takes
    # hundreds.
    config = config(capture_content: true)
    writer = AgentTrail::BigQueryWriter.new(config: config, table: FakeTable.new, logger: Logger.new(File::NULL))
    off = []
    on = []
    10.times do
      off << timed_turns(30)
      subscriptions = subscribe(config, writer)
      on << timed_turns(30)
      unsubscribe(subscriptions)
    end
    writer.close
    report("agent turn wall time, without agent_trail", format("%.2f ms", median(off) * 1000))
    report("agent turn wall time, with agent_trail (capture_content)", format("%.2f ms", median(on) * 1000))
  ensure
    server&.stop
  end

  def timed_turns(count)
    started = now
    count.times { agent_turn }
    (now - started) / count
  end

  # Rows like the ones a real turn makes, with replies of about text_bytes.
  def sample_rows(text_bytes)
    self.server = FakeOpenAI.new
    rows = []
    subscriptions = subscribe(config(capture_content: true), ->(written) { rows.concat(written) })
    agent_turn
    unsubscribe(subscriptions)
    server.stop
    text = "The refund for order 7 goes back to the card it was charged to. " * (text_bytes / 64)
    rows.map do |row|
      next row unless row["event_type"] == "LLM_RESPONSE"

      row.merge("content" => {"response" => text, "usage" => row.dig("content", "usage")})
    end
  end

  def outage_rows = outage("rows of about 1 KB", 0)

  def outage_replies = outage("replies of about 20 KB", 20_000)

  # Each shape runs in a process of its own, so one's freed memory does not
  # hide the other's growth.
  def outage(label, text_bytes)
    puts "outage, #{label}: BigQuery hangs while 800,000 rows come in"
    rows = sample_rows(text_bytes)
    table = FakeTable.new
    table.hang!
    log = StringIO.new
    writer = AgentTrail::BigQueryWriter.new(config: config, table: table, logger: Logger.new(log))
    before = rss_mb
    offered = 0
    [100_000, 800_000].each do |target|
      while offered < target
        writer.call(rows.map { |row| row.merge("event_id" => SecureRandom.uuid) })
        offered += rows.size
      end
      report("after #{offered} rows: held / RSS growth", format("%d / %.1f MB", writer.pending_count, rss_mb - before))
    end
    # A row offered once the buffer is full is encoded, then dropped.
    started = now
    10_000.times { writer.call([rows.last.merge("event_id" => SecureRandom.uuid)]) }
    report("writer.call per row, buffer full (dropped)", format("%.1f µs", (now - started) / 10_000 * 1e6))
    report("log lines about drops", log.string.lines.grep(/dropped/).size.to_s)
    writer.close(timeout: 0.1)
  end

  def shutdown
    puts "shutdown: close with 10,000 rows buffered"
    rows = sample_rows(0)
    {"insertAll takes 0.2 s (healthy)" => 0.2, "insertAll hangs" => nil}.each do |label, latency|
      table = FakeTable.new(latency: latency || 0)
      table.hang! unless latency
      writer = AgentTrail::BigQueryWriter.new(config: config, table: table, logger: Logger.new(File::NULL))
      count = 0
      while count + rows.size <= 10_000
        writer.call(rows.map { |row| row.merge("event_id" => SecureRandom.uuid) })
        count += rows.size
      end
      started = now
      writer.close
      report(label, format("close returned in %.2f s, %d rows sent", now - started, table.rows))
    end
  end

  # The real insertAll, when a throwaway test project is set (see
  # spec/support/real_bigquery.rb). Writes 10,000 rows to it.
  def bigquery
    project = ENV["AGENT_TRAIL_BQ_PROJECT"]
    dataset = ENV["AGENT_TRAIL_BQ_DATASET"]
    return puts("bigquery: skipped; set AGENT_TRAIL_BQ_PROJECT and AGENT_TRAIL_BQ_DATASET") if [project, dataset].any? { |v| v.to_s.empty? }

    require "google/cloud/bigquery"
    puts "bigquery: the real insertAll from this machine"
    table = Google::Cloud::Bigquery.new(project_id: project).dataset(dataset, skip_lookup: true).table("agent_events", skip_lookup: true)
    timed = Class.new(SimpleDelegator) do
      attr_reader :seconds

      def insert(...)
        started = Bench.now
        super
      ensure
        (@seconds ||= []) << Bench.now - started
      end
    end.new(table)
    rows = sample_rows(0).map { |row| row.merge("user_id" => "bench") }
    writer = AgentTrail::BigQueryWriter.new(config: config, table: timed, logger: Logger.new($stderr))
    count = 0
    while count + rows.size <= 10_000
      writer.call(rows.map { |row| row.merge("event_id" => SecureRandom.uuid) })
      count += rows.size
    end
    started = now
    writer.close(timeout: 120)
    seconds = timed.seconds.drop(1) # the first opens the connection
    report("insertAll of 500 rows (median of #{seconds.size})", format("%.2f s", median(seconds)))
    report("close with 10,000 rows buffered", format("%.2f s", now - started))
  end
end

part = ARGV.first
if part
  abort "unknown part #{part}; one of #{Bench::PARTS.join(", ")}" unless Bench::PARTS.include?(part)
  Bench.public_send(part)
else
  Bench::PARTS.each { |name| system(RbConfig.ruby, __FILE__, name, exception: true) }
end
