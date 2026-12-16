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
