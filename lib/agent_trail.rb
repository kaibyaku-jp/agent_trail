# frozen_string_literal: true

require_relative "agent_trail/version"

module AgentTrail
  class Error < StandardError; end
end

require_relative "agent_trail/configuration"
require_relative "agent_trail/ids"
require_relative "agent_trail/context"
require_relative "agent_trail/sampling"
require_relative "agent_trail/first_chunk"
require_relative "agent_trail/schema"
require_relative "agent_trail/llm_call"
require_relative "agent_trail/row_builder"
require_relative "agent_trail/ruby_llm/subscriber"
require_relative "agent_trail/anthropic"
require_relative "agent_trail/openai"
require_relative "agent_trail/job_context"
require_relative "agent_trail/bigquery_writer"
require_relative "agent_trail/table_creator"
require_relative "agent_trail/ecs_credentials"
require_relative "agent_trail/railtie" if defined?(Rails::Railtie)

# Records LLM events from Rails apps in the BigQuery Agent Analytics
# agent_events format. See docs/concept.md for the plan.
module AgentTrail
  @start_mutex = Mutex.new

  class << self
    def config
      @config ||= Configuration.new
    end

    def configure
      yield config
    end

    # Puts the settings back to their defaults. Meant for tests.
    def reset_config!
      @config = Configuration.new
    end

    # Ties the LLM calls made inside the block to a session, a user and a
    # prompt version. Blocks can be nested; inner values win.
    #
    #   AgentTrail.with_context(session_id: conversation.id, user_id: current_user.id,
    #                           prompt_version: "support-v12") do
    #     RubyLLM.chat.ask(message)
    #   end
    def with_context(**values, &)
      Context.with(**values, &)
    end

    def current_context
      Context.current
    end

    # Wraps a streaming block so the LLM_RESPONSE row gets
    # time_to_first_token_ms: how long the model took to send its first
    # chunk. RubyLLM does not report it, so it is timed only for replies
    # streamed through a block made here.
    #
    #   chat.ask(message, &AgentTrail.stream { |chunk| broadcast(chunk.content) })
    def stream(&block)
      raise ArgumentError, "AgentTrail.stream needs a block" unless block

      proc do |chunk|
        FirstChunk.mark
        block.call(chunk)
      end
    end

    # Records RubyLLM calls, and the anthropic and openai gems' (see
    # AgentTrail::Anthropic and AgentTrail::OpenAI), to BigQuery: subscribes
    # a BigQueryWriter and stops it, sending what is buffered, when the
    # process exits. Rails apps get this from the Railtie; call it yourself
    # elsewhere. Does nothing when disabled, when already started, or, with
    # a warning, when no dataset is set. Returns true when it started.
    def start(logger: nil)
      @start_mutex.synchronize do
        return false if @writer || !config.enabled

        if config.dataset_id.to_s.empty?
          (logger || Logger.new($stderr)).warn("agent_trail is not recording: set AgentTrail.config.dataset_id")
          return false
        end

        @writer = BigQueryWriter.new(config: config, logger: logger)
        @subscription = RubyLLM::Subscriber.subscribe(sink: @writer, config: config, logger: logger)
        Anthropic.processor.logger = logger if logger
        if !Anthropic.attach && defined?(::Anthropic::Client)
          (logger || Logger.new($stderr)).info("agent_trail: no OpenTelemetry SDK is set up, so only Anthropic " \
            "clients given AgentTrail::Anthropic.tracer_provider are recorded")
        end
        OpenAI.recorder.logger = logger if logger
        OpenAI.install
        unless @at_exit_registered
          at_exit { AgentTrail.stop }
          @at_exit_registered = true
        end
        true
      end
    end

    # The writer AgentTrail.start started; nil when stopped.
    attr_reader :writer # :nodoc:

    # Stops recording and sends what is buffered, waiting up to timeout
    # seconds.
    def stop(timeout: 10)
      writer = @start_mutex.synchronize do
        Array(@subscription).each { |subscription| ActiveSupport::Notifications.unsubscribe(subscription) }
        @subscription = nil
        @writer.tap { @writer = nil }
      end
      writer&.close(timeout: timeout)
      nil
    end
  end
end
