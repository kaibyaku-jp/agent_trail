# frozen_string_literal: true

require "opentelemetry/sdk"

RSpec.describe AgentTrail::Anthropic do
  let(:sdk_provider) { OpenTelemetry::SDK::Trace::TracerProvider.new }

  def anthropic_span(provider)
    provider.tracer(AgentTrail::Anthropic::SpanProcessor::SCOPE)
      .in_span("anthropic.messages.create", attributes: {"gen_ai.operation.name" => "chat", "gen_ai.request.model" => "m"}) { nil }
  end

  describe ".attach" do
    it "adds the processor to the app's OpenTelemetry SDK provider, once" do
      allow(OpenTelemetry).to receive(:tracer_provider).and_return(sdk_provider)
      allow(sdk_provider).to receive(:add_span_processor).and_call_original

      expect(described_class.attach).to be(true)
      expect(described_class.attach).to be(true)
      expect(sdk_provider).to have_received(:add_span_processor).with(described_class.processor).once
    end

    it "does nothing without an SDK provider" do
      allow(OpenTelemetry).to receive(:tracer_provider).and_return(OpenTelemetry::Internal::ProxyTracerProvider.new)

      expect(described_class.attach).to be(false)
    end
  end

  describe ".tracer_provider" do
    it "is one SDK provider that sends the anthropic gem's spans to the running writer" do
      rows = []
      allow(AgentTrail).to receive(:writer).and_return(->(written) { rows.concat(written) })

      provider = described_class.tracer_provider
      expect(described_class.tracer_provider).to be(provider)
      anthropic_span(provider)

      expect(rows.map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE])
    end

    context "with a fresh provider" do
      let(:rows) { [] }

      before { allow(AgentTrail).to receive(:writer).and_return(->(written) { rows.concat(written) }) }

      def fresh_provider
        described_class.send(:private_provider).tap { |p| p.add_span_processor(described_class.processor) }
      end

      it "keeps spans under a parent that the app's tracing did not sample" do
        unsampled = OpenTelemetry::Trace.non_recording_span(OpenTelemetry::Trace::SpanContext.new(
          trace_flags: OpenTelemetry::Trace::TraceFlags::DEFAULT
        ))
        OpenTelemetry::Context.with_current(OpenTelemetry::Trace.context_with_span(unsampled)) do
          anthropic_span(fresh_provider)
        end

        expect(rows.map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE])
      end

      it "ignores the sampler and attribute limits that OTEL_ variables set for the app" do
        env = {"OTEL_TRACES_SAMPLER" => "always_off", "OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "40"}
        provider = with_env(env) { fresh_provider }
        provider.tracer(AgentTrail::Anthropic::SpanProcessor::SCOPE).in_span("anthropic.messages.create",
          attributes: {"gen_ai.operation.name" => "chat", "gen_ai.request.model" => "m" * 100}) { nil }

        expect(rows.map { |r| r["event_type"] }).to eq(%w[LLM_REQUEST LLM_RESPONSE])
        expect(rows.first["attributes"]["model"]).to eq("m" * 100)
      end

      def with_env(values)
        saved = values.keys.to_h { |k| [k, ENV[k]] }
        values.each { |k, v| ENV[k] = v }
        yield
      ensure
        saved.each { |k, v| ENV[k] = v }
      end
    end

    it "records nothing while agent_trail is stopped" do
      allow(AgentTrail).to receive(:writer).and_return(nil)

      expect { anthropic_span(described_class.tracer_provider) }.not_to raise_error
    end
  end

  describe AgentTrail::Anthropic::SpanProcessor do
    it "logs and drops a span the sink fails on, without raising" do
      log = StringIO.new
      processor = described_class.new(sink: ->(_rows) { raise "boom: secret text" }, config: AgentTrail::Configuration.new,
        logger: Logger.new(log))
      sdk_provider.add_span_processor(processor)

      expect { anthropic_span(sdk_provider) }.not_to raise_error
      expect(log.string).to include("agent_trail dropped an Anthropic span anthropic.messages.create: RuntimeError")
      expect(log.string).not_to include("secret")
    end
  end
end
