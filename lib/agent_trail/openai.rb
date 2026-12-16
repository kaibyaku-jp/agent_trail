# frozen_string_literal: true

require_relative "openai/recorder"

module AgentTrail
  # Records the calls of the openai gem (OpenAI's official SDK): chat
  # completions and the Responses API, streams included, and the chat tool
  # runner as an agent with its calls and tool runs. The gem has no tracing
  # of its own, so agent_trail puts a module in front of
  # OpenAI::Client#request, which every call goes through, and one in front
  # of the tool runner. AgentTrail.start does this when the gem is loaded;
  # an app that loads the gem later calls AgentTrail::OpenAI.install itself.
  #
  # The ruby-openai gem, which also defines OpenAI::Client, is a different
  # library and is left alone.
  module OpenAI
    @mutex = Mutex.new

    # Put in front of OpenAI::Client#request.
    module ClientPatch
      def request(req)
        AgentTrail::OpenAI.recorder.request(self, req) { |sent| super(sent) }
      end
    end

    # Put in front of OpenAI::Helpers::Chat::ToolRunner, which
    # client.chat.completions.run_tools runs: the loop is an agent, and each
    # handler the runner is about to call is wrapped to record its run.
    module ToolRunnerPatch
      def run
        AgentTrail::OpenAI.recorder.agent(@params) { super }
      end

      private

      def prepare(call)
        AgentTrail::OpenAI.recorder.with_tool_recorded(super)
      end
    end

    class << self
      # The one recorder; it sends to the writer AgentTrail.start started.
      def recorder
        @recorder || @mutex.synchronize { @recorder ||= Recorder.new }
      end

      attr_writer :recorder # :nodoc:

      # Puts ClientPatch in front of OpenAI::Client#request, and
      # ToolRunnerPatch in front of the tool runner, once. Returns whether
      # the official gem is loaded to do it to.
      def install
        return false unless official_gem?

        @mutex.synchronize do
          ::OpenAI::Client.prepend(ClientPatch) unless ::OpenAI::Client.include?(ClientPatch)
          runner = tool_runner
          runner.prepend(ToolRunnerPatch) if runner && !runner.include?(ToolRunnerPatch)
        end
        true
      end

      private

      def official_gem?
        defined?(::OpenAI::Client) && defined?(::OpenAI::Internal::Transport::BaseClient) &&
          ::OpenAI::Client < ::OpenAI::Internal::Transport::BaseClient &&
          ::OpenAI::Client.method_defined?(:request)
      end

      # The tool runner, when this version of the gem has one shaped as
      # ToolRunnerPatch expects.
      def tool_runner
        return unless defined?(::OpenAI::Helpers::Chat::ToolRunner)

        runner = ::OpenAI::Helpers::Chat::ToolRunner
        runner if runner.method_defined?(:run) && runner.private_method_defined?(:prepare)
      end
    end
  end
end
