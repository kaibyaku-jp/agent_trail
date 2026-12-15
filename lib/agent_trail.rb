# frozen_string_literal: true

require_relative "agent_trail/version"
require_relative "agent_trail/configuration"
require_relative "agent_trail/ids"
require_relative "agent_trail/context"
require_relative "agent_trail/schema"
require_relative "agent_trail/llm_call"
require_relative "agent_trail/row_builder"
require_relative "agent_trail/ruby_llm/subscriber"
require_relative "agent_trail/job_context"
require_relative "agent_trail/bigquery_writer"

# Records LLM events from Rails apps in the BigQuery Agent Analytics
# agent_events format. See docs/concept.md for the plan.
module AgentTrail
  class Error < StandardError; end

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
  end
end
