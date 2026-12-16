# frozen_string_literal: true

require_relative "openai/recorder"

module AgentTrail
  # Records the calls of the openai gem (OpenAI's official SDK): chat
  # completions and the Responses API, streams and the chat tool runner's
  # calls included. The gem has no tracing of its own, so agent_trail puts a
  # module in front of OpenAI::Client#request, which every call goes
  # through. AgentTrail.start does this when the gem is loaded; an app that
  # loads the gem later calls AgentTrail::OpenAI.install itself.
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

    class << self
      # The one recorder; it sends to the writer AgentTrail.start started.
      def recorder
        @recorder || @mutex.synchronize { @recorder ||= Recorder.new }
      end

      attr_writer :recorder # :nodoc:

      # Puts ClientPatch in front of OpenAI::Client#request, once. Returns
      # whether the official gem is loaded to do it to.
      def install
        return false unless official_gem?

        @mutex.synchronize do
          ::OpenAI::Client.prepend(ClientPatch) unless ::OpenAI::Client.include?(ClientPatch)
        end
        true
      end

      private

      def official_gem?
        defined?(::OpenAI::Client) && defined?(::OpenAI::Internal::Transport::BaseClient) &&
          ::OpenAI::Client < ::OpenAI::Internal::Transport::BaseClient &&
          ::OpenAI::Client.method_defined?(:request)
      end
    end
  end
end
