# frozen_string_literal: true

require_relative "anthropic/span_processor"

module AgentTrail
  # Records the calls of the anthropic gem (Anthropic's official SDK) from
  # the OpenTelemetry spans it makes itself. Spans are made only by an
  # OpenTelemetry SDK tracer provider, so the app needs the
  # opentelemetry-sdk gem, and the processor has to see the spans:
  #
  # - An app that configures OpenTelemetry (OpenTelemetry::SDK.configure)
  #   needs nothing more: AgentTrail.start adds the processor to that
  #   provider.
  # - Otherwise, give the client agent_trail's own provider, which exports
  #   nothing else:
  #
  #     Anthropic::Client.new(open_telemetry: {tracer_provider: AgentTrail::Anthropic.tracer_provider})
  #
  # With capture_content, also pass traces: {content_mode: :content}, or the
  # gem leaves the text off its spans.
  module Anthropic
    @mutex = Mutex.new
    @attached = {}.compare_by_identity

    class << self
      # The one processor; it sends to the writer AgentTrail.start started.
      def processor
        @mutex.synchronize { @processor ||= SpanProcessor.new }
      end

      # A tracer provider that only records the anthropic gem's spans for
      # agent_trail. Needs the opentelemetry-sdk gem.
      def tracer_provider
        require "opentelemetry/sdk"
        span_processor = processor
        @mutex.synchronize do
          @tracer_provider ||= ::OpenTelemetry::SDK::Trace::TracerProvider.new.tap do |provider|
            provider.add_span_processor(span_processor)
          end
        end
      end

      # Adds the processor to the app's global OpenTelemetry SDK tracer
      # provider, once. Returns whether there was one to add it to.
      def attach
        return false unless defined?(::OpenTelemetry) && ::OpenTelemetry.respond_to?(:tracer_provider)

        provider = ::OpenTelemetry.tracer_provider
        return false unless provider.respond_to?(:add_span_processor)

        span_processor = processor
        @mutex.synchronize do
          next true if @attached[provider] || provider.equal?(@tracer_provider)

          provider.add_span_processor(span_processor)
          @attached[provider] = true
        end
      end
    end
  end
end
