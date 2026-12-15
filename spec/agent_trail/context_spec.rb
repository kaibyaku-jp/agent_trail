# frozen_string_literal: true

RSpec.describe "AgentTrail.with_context" do
  it "is empty outside any block" do
    expect(AgentTrail.current_context).to eq({})
  end

  it "holds the values inside the block and clears them after" do
    seen = nil
    AgentTrail.with_context(session_id: "c-1", user_id: 42, prompt_version: "v1") do
      seen = AgentTrail.current_context
    end

    expect(seen).to eq(session_id: "c-1", user_id: 42, prompt_version: "v1")
    expect(AgentTrail.current_context).to eq({})
  end

  it "returns the value of the block" do
    expect(AgentTrail.with_context(session_id: "c-1") { :reply }).to eq(:reply)
  end

  it "lets inner blocks add and override values, then restores the outer ones" do
    inner = nil
    AgentTrail.with_context(session_id: "c-1", prompt_version: "v1") do
      AgentTrail.with_context(prompt_version: "v2", user_id: 7) do
        inner = AgentTrail.current_context
      end
      expect(AgentTrail.current_context).to eq(session_id: "c-1", prompt_version: "v1")
    end

    expect(inner).to eq(session_id: "c-1", prompt_version: "v2", user_id: 7)
  end

  it "restores the outer values when the block raises" do
    AgentTrail.with_context(session_id: "c-1") do
      expect {
        AgentTrail.with_context(session_id: "c-2") { raise "boom" }
      }.to raise_error("boom")
      expect(AgentTrail.current_context).to eq(session_id: "c-1")
    end
  end

  it "is seen by threads started inside the block" do
    seen = AgentTrail.with_context(session_id: "c-1") do
      Thread.new { AgentTrail.current_context }.value
    end

    expect(seen).to eq(session_id: "c-1")
  end

  it "is not seen by threads started outside the block" do
    started = Queue.new
    go = Queue.new
    outside = Thread.new do
      started << true
      go.pop
      AgentTrail.current_context
    end
    started.pop

    AgentTrail.with_context(session_id: "c-1") do
      go << true
      expect(outside.value).to eq({})
    end
  end

  it "returns a frozen hash so callers cannot change it" do
    AgentTrail.with_context(session_id: "c-1") do
      expect(AgentTrail.current_context).to be_frozen
    end
  end

  it "rejects unknown keys, naming the known ones" do
    expect { AgentTrail.with_context(sesion_id: "c-1") {} }
      .to raise_error(ArgumentError, /unknown context key: sesion_id.*session_id, user_id, prompt_version/)
  end

  it "leaves the outer context alone when it rejects a key" do
    AgentTrail.with_context(session_id: "c-1") do
      expect { AgentTrail.with_context(nope: 1) {} }.to raise_error(ArgumentError)
      expect(AgentTrail.current_context).to eq(session_id: "c-1")
    end
  end
end

RSpec.describe "AgentTrail.configure" do
  after { AgentTrail.reset_config! }

  it "yields the settings" do
    AgentTrail.configure do |c|
      c.project_id = "example-project"
      c.agent_name = "support_bot"
    end

    expect(AgentTrail.config).to have_attributes(project_id: "example-project", agent_name: "support_bot")
  end

  it "goes back to the defaults on reset_config!" do
    AgentTrail.configure { |c| c.capture_content = true }
    AgentTrail.reset_config!

    expect(AgentTrail.config.capture_content).to be(false)
  end
end

RSpec.describe "AgentTrail::Context.current_run" do
  it "is nil outside any block" do
    expect(AgentTrail::Context.current_run).to be_nil
  end

  it "gives the outermost block one trace and invocation that inner blocks share" do
    outer = inner = nil
    AgentTrail.with_context(session_id: "c-1") do
      outer = AgentTrail::Context.current_run
      AgentTrail.with_context(user_id: 1) { inner = AgentTrail::Context.current_run }
    end

    expect(outer.trace_id).to match(/\A\h{32}\z/)
    expect(outer.invocation_id).to match(/\Ae-\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/)
    expect(inner).to eq(outer)
    expect(AgentTrail::Context.current_run).to be_nil
  end

  it "starts a new run for the next block" do
    first = AgentTrail.with_context(session_id: "c-1") { AgentTrail::Context.current_run }
    second = AgentTrail.with_context(session_id: "c-1") { AgentTrail::Context.current_run }
    expect(second.trace_id).not_to eq(first.trace_id)
  end

  describe "threads that outlive the block" do
    it "see the context while the block runs, and nothing after it ends" do
      during = Queue.new
      after = Queue.new
      go = Queue.new
      thread = nil
      AgentTrail.with_context(user_id: "alice") do
        thread = Thread.new do
          during << AgentTrail.current_context
          go.pop
          after << [AgentTrail.current_context, AgentTrail::Context.current_run]
        end
        expect(during.pop).to eq(user_id: "alice")
      end
      go << :ok
      thread.join

      expect(after.pop).to eq([{}, nil])
    end

    it "fall back to the enclosing block that is still running" do
      go = Queue.new
      seen = Queue.new
      thread = nil
      AgentTrail.with_context(session_id: "c-1") do
        AgentTrail.with_context(user_id: "alice") do
          thread = Thread.new do
            go.pop
            seen << AgentTrail.current_context
          end
        end
        go << :ok
        thread.join
      end

      expect(seen.pop).to eq(session_id: "c-1")
    end
  end

  describe "invocations" do
    def invocations
      events = []
      subscription = ActiveSupport::Notifications.subscribe("invocation.agent_trail") { |*, payload| events << payload }
      yield
      events
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it "reports an outermost block that recorded a call, with its span and times" do
      run = nil
      events = invocations do
        AgentTrail.with_context(session_id: "c-1") do
          run = AgentTrail::Context.current_run
          AgentTrail::Context.record!
        end
      end

      invocation = events.first[:invocation]
      expect(events.size).to eq(1)
      expect(invocation.span_id).to eq(run.span_id).and match(/\A\h{16}\z/)
      expect(invocation.finished_at).to be >= invocation.started_at
      expect(events.first[:context]).to eq(session_id: "c-1")
    end

    it "reports a block stopped by an exception outside StandardError as an error" do
      events = invocations do
        expect do
          AgentTrail.with_context(session_id: "c-1") do
            AgentTrail::Context.record!
            raise Interrupt
          end
        end.to raise_error(Interrupt)
      end

      expect(events.first[:invocation].error).to be_an(Interrupt)
    end

    it "keeps the block's own error when a subscriber fails" do
      failing = ActiveSupport::Notifications.subscribe("invocation.agent_trail") { raise IOError }
      expect do
        AgentTrail.with_context(session_id: "c-1") do
          AgentTrail::Context.record!
          raise KeyError
        end
      end.to raise_error(KeyError)
      expect(AgentTrail.with_context(session_id: "c-1") { AgentTrail::Context.record! && :ok }).to eq(:ok)
    ensure
      ActiveSupport::Notifications.unsubscribe(failing)
    end

    it "carries the invocation span through dump, and drops one that does not look like a span" do
      payload = AgentTrail.with_context(session_id: "c-1") { AgentTrail::Context.dump }
      expect(payload["span_id"]).to match(/\A\h{16}\z/)

      run = AgentTrail::Context.restore(payload.merge("span_id" => "nope")) { AgentTrail::Context.current_run }
      expect(run.trace_id).to eq(payload["trace_id"])
      expect(run.span_id).to be_nil
    end
  end
end

RSpec.describe "AgentTrail.with_context inside an OpenTelemetry span" do
  require "opentelemetry"

  it "takes the span's trace ID, and keeps it in jobs it enqueues" do
    span_context = OpenTelemetry::Trace::SpanContext.new
    dumped = nil
    run = OpenTelemetry::Trace.with_span(OpenTelemetry::Trace.non_recording_span(span_context)) do
      AgentTrail.with_context(session_id: "c-1") do
        dumped = AgentTrail::Context.dump
        AgentTrail::Context.current_run
      end
    end

    expect(run.trace_id).to eq(span_context.hex_trace_id)
    expect(dumped["trace_id"]).to eq(span_context.hex_trace_id)
    expect(AgentTrail::Context.restore(dumped) { AgentTrail::Context.current_run.trace_id }).to eq(span_context.hex_trace_id)
  end
end
