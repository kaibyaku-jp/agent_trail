# frozen_string_literal: true

require "opentelemetry"

RSpec.describe AgentTrail::Ids do
  def in_span(context = OpenTelemetry::Trace::SpanContext.new, &)
    OpenTelemetry::Trace.with_span(OpenTelemetry::Trace.non_recording_span(context), &)
  end

  describe ".trace_id" do
    it "is a new 32-character hex ID each time outside any OpenTelemetry span" do
      ids = Array.new(2) { described_class.trace_id }

      expect(ids).to all(match(/\A\h{32}\z/))
      expect(ids.uniq.size).to eq(2)
    end

    it "is the current OpenTelemetry span's trace ID inside one" do
      context = OpenTelemetry::Trace::SpanContext.new

      expect(in_span(context) { described_class.trace_id }).to eq(context.hex_trace_id)
    end

    it "is a new one when the current span is not valid" do
      invalid = OpenTelemetry::Trace::SpanContext::INVALID

      expect(in_span(invalid) { described_class.trace_id }).to match(/\A\h{32}\z/).and(satisfy { |id| id != invalid.hex_trace_id })
    end

    it "is a new one when OpenTelemetry fails" do
      allow(OpenTelemetry::Trace).to receive(:current_span).and_raise("broken")

      expect(described_class.trace_id).to match(/\A\h{32}\z/)
    end
  end
end
