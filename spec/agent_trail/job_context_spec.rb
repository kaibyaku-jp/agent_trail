# frozen_string_literal: true

require "active_job"
require "json"

ActiveJob::Base.logger = Logger.new(nil)

class AgentTrailRecordingJob < ActiveJob::Base
  include AgentTrail::JobContext

  class_attribute :seen, default: []

  def perform(label)
    seen << [label, AgentTrail.current_context, AgentTrail::Context.current_run]
  end
end

class AgentTrailFlakyJob < ActiveJob::Base
  include AgentTrail::JobContext

  class Boom < StandardError; end

  retry_on Boom, wait: 0, attempts: 2

  def perform
    raise Boom
  end
end

class AgentTrailLlmJob < ActiveJob::Base
  include AgentTrail::JobContext

  def perform
    ActiveSupport::Notifications.instrument("chat.ruby_llm", model: "m", input_messages: []) {}
  end
end

RSpec.describe AgentTrail::JobContext do
  before do
    ActiveJob::Base.queue_adapter = :test
    AgentTrailRecordingJob.seen = []
  end

  let(:adapter) { ActiveJob::Base.queue_adapter }

  # What a worker process does: read the job back from the queued data and
  # run it, with no context of its own.
  def run_enqueued
    adapter.enqueued_jobs.shift.then { |data| ActiveJob::Base.execute(data) } until adapter.enqueued_jobs.empty?
  end

  it "runs the job inside the context it was enqueued in" do
    run = nil
    AgentTrail.with_context(session_id: "c-1", user_id: 42, prompt_version: "v1") do
      run = AgentTrail::Context.current_run
      AgentTrailRecordingJob.perform_later("a")
    end

    expect(AgentTrail.current_context).to eq({})
    run_enqueued

    label, context, job_run = AgentTrailRecordingJob.seen.first
    expect(label).to eq("a")
    expect(context).to eq(session_id: "c-1", user_id: "42", prompt_version: "v1")
    expect(job_run).to eq(run)
    expect(AgentTrail.current_context).to eq({})
    expect(AgentTrail::Context.current_run).to be_nil
  end

  it "stores the context as strings under agent_trail in the job data" do
    AgentTrail.with_context(session_id: "c-1", user_id: 42) do
      AgentTrailRecordingJob.perform_later("a")
    end

    payload = adapter.enqueued_jobs.first.fetch("agent_trail")
    expect(payload).to include("session_id" => "c-1", "user_id" => "42")
    expect(payload["trace_id"]).to match(/\A\h{32}\z/)
    expect(payload["invocation_id"]).to start_with("e-")
    expect(JSON.parse(JSON.generate(payload))).to eq(payload)
  end

  it "adds nothing to a job enqueued outside any with_context block" do
    AgentTrailRecordingJob.perform_later("a")

    expect(adapter.enqueued_jobs.first).not_to have_key("agent_trail")
    run_enqueued
    _, context, run = AgentTrailRecordingJob.seen.first
    expect(context).to eq({})
    expect(run).to be_nil
  end

  it "keeps the context when a job is retried" do
    AgentTrail.with_context(session_id: "c-1") { AgentTrailFlakyJob.perform_later }
    first = adapter.enqueued_jobs.first.fetch("agent_trail")

    ActiveJob::Base.execute(adapter.enqueued_jobs.shift)

    expect(adapter.enqueued_jobs.size).to eq(1)
    expect(adapter.enqueued_jobs.first.fetch("agent_trail")).to eq(first)
  end

  it "runs a job made by an older or newer version without failing" do
    AgentTrailRecordingJob.perform_later("a")
    data = adapter.enqueued_jobs.shift
    ActiveJob::Base.execute(data.merge("agent_trail" => {"session_id" => "c-1", "team_id" => "t-1"}))
    ActiveJob::Base.execute(data.merge("agent_trail" => "garbage"))
    ActiveJob::Base.execute(data.merge("agent_trail" => {"trace_id" => "a" * 32, "invocation_id" => "e-1",
                                                         "session_id" => "c-1", "team_id" => "t-1"}))

    contexts = AgentTrailRecordingJob.seen.map { |_, context, _| context }
    expect(contexts).to eq([{}, {}, {session_id: "c-1"}])
  end

  it "ignores a payload whose IDs or values do not look like its own" do
    AgentTrailRecordingJob.perform_later("a")
    data = adapter.enqueued_jobs.shift
    good = {"trace_id" => "a" * 32, "invocation_id" => "e-1"}
    [
      good.merge("trace_id" => "not hex"),
      good.merge("invocation_id" => "e-#{"x" * 100}"),
      good.merge("trace_id" => ["a" * 32])
    ].each { |payload| ActiveJob::Base.execute(data.merge("agent_trail" => payload)) }
    ActiveJob::Base.execute(data.merge("agent_trail" => good.merge("user_id" => "u" * 2000, "session_id" => {"a" => 1})))

    seen = AgentTrailRecordingJob.seen.map { |_, context, run| [context, run&.trace_id] }
    expect(seen).to eq([[{}, nil], [{}, nil], [{}, nil], [{}, "a" * 32]])
  end

  it "runs a job without a payload with no context, even on a thread that inherited one" do
    AgentTrailRecordingJob.perform_later("a")
    data = adapter.enqueued_jobs.shift
    worker = nil
    jobs = Queue.new
    AgentTrail.with_context(user_id: "alice") do
      worker = Thread.new { ActiveJob::Base.execute(jobs.pop) }
    end
    jobs << data
    worker.join

    _, context, run = AgentTrailRecordingJob.seen.first
    expect(context).to eq({})
    expect(run).to be_nil
  end

  it "runs a job without a payload with no context while another user's block is still running" do
    AgentTrailRecordingJob.perform_later("a")
    data = adapter.enqueued_jobs.shift
    AgentTrail.with_context(session_id: "other", user_id: "bob") do
      Thread.new { ActiveJob::Base.execute(data) }.join
    end

    _, context, run = AgentTrailRecordingJob.seen.first
    expect(context).to eq({})
    expect(run).to be_nil
  end

  it "runs a job without a payload outside an agent its thread inherited" do
    AgentTrailRecordingJob.perform_later("a")
    data = adapter.enqueued_jobs.shift
    token = Object.new
    AgentTrail::Context.start_agent("SupportAgent", token)
    Thread.new { ActiveJob::Base.execute(data) }.join
    AgentTrail::Context.finish_agent(token)

    expect(AgentTrailRecordingJob.seen.first.last).to be_nil
  end

  describe "the block's INVOCATION rows" do
    let(:rows) { [] }
    let!(:subscriptions) do
      AgentTrail::RubyLLM::Subscriber.subscribe(sink: ->(r) { rows.concat(r) }, logger: Logger.new(nil))
    end

    after { subscriptions.each { |s| ActiveSupport::Notifications.unsubscribe(s) } }

    def types = rows.map { |r| r["event_type"] }

    it "come from the calls of a job run with perform_now in the block" do
      AgentTrail.with_context(session_id: "c-1", prompt_version: "v1") { AgentTrailLlmJob.perform_now }

      expect(types).to eq(%w[LLM_REQUEST LLM_RESPONSE INVOCATION_STARTING INVOCATION_COMPLETED])
      invocation = rows.find { |r| r["event_type"] == "INVOCATION_STARTING" }
      expect(rows.first["parent_span_id"]).to eq(invocation["span_id"])
    end

    it "come from the calls of a job run by the inline adapter" do
      ActiveJob::Base.queue_adapter = :inline
      AgentTrail.with_context(session_id: "c-1", prompt_version: "v1") { AgentTrailLlmJob.perform_later }

      expect(types).to eq(%w[LLM_REQUEST LLM_RESPONSE INVOCATION_STARTING INVOCATION_COMPLETED])
    end

    it "are written for a block that only enqueues a job, so the job's rows have their parent" do
      AgentTrail.with_context(session_id: "c-1", prompt_version: "v1") { AgentTrailLlmJob.perform_later }
      run_enqueued

      invocation = rows.find { |r| r["event_type"] == "INVOCATION_STARTING" }
      expect(rows.find { |r| r["event_type"] == "LLM_REQUEST" }["parent_span_id"]).to eq(invocation["span_id"])
    end
  end

  it "records the job's LLM calls under the enqueuing conversation's trace" do
    rows = []
    subscriber = AgentTrail::RubyLLM::Subscriber.new(sink: ->(r) { rows.concat(r) }, logger: Logger.new(nil))
    trace_id = nil
    AgentTrail.with_context(session_id: "c-1", prompt_version: "v1") do
      trace_id = AgentTrail::Context.current_run.trace_id
      AgentTrailLlmJob.perform_later
    end

    ActiveSupport::Notifications.subscribed(subscriber, "chat.ruby_llm") { run_enqueued }

    expect(rows.map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE])
    expect(rows.map { |r| r["trace_id"] }.uniq).to eq([trace_id])
    expect(rows.map { |r| r["session_id"] }.uniq).to eq(["c-1"])
  end
end

RSpec.describe "AgentTrail::Context.restore" do
  it "lets the block's return value through" do
    expect(AgentTrail::Context.restore(nil) { :ok }).to eq(:ok)
    payload = AgentTrail.with_context(session_id: "c-1") { AgentTrail::Context.dump }
    expect(AgentTrail::Context.restore(payload) { :ok }).to eq(:ok)
  end
end
