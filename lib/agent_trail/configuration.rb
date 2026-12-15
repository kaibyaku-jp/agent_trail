# frozen_string_literal: true

module AgentTrail
  # Settings from config/initializers. Defaults keep prompt and response text
  # out of the log, so recording content has to be turned on on purpose.
  class Configuration
    attr_accessor :project_id, :dataset_id, :table_id, :agent_name, :capture_content, :redact, :enabled

    # What to authenticate to BigQuery with, passed to google-cloud-bigquery
    # as it is: a Google::Auth credentials object, or the path to a credential
    # file. nil, the default, uses Application Default Credentials. On AWS
    # ECS, use AgentTrail::EcsCredentials.load.
    attr_accessor :credentials
    attr_reader :sample_rate, :content_history

    CONTENT_HISTORY = %i[latest full].freeze

    def initialize
      @project_id = nil
      @credentials = nil
      @dataset_id = nil
      @table_id = "agent_events"
      @agent_name = nil
      @capture_content = false
      @redact = nil
      @sample_rate = 1.0
      @content_history = :latest
      @enabled = true
    end

    def sample_rate=(rate)
      unless rate.is_a?(Numeric) && rate >= 0 && rate <= 1
        raise ArgumentError, "sample_rate must be a number from 0 to 1, got #{rate.inspect}"
      end
      @sample_rate = rate.to_f
    end

    # With capture_content on, which messages an LLM_REQUEST row keeps:
    # :latest, the default, keeps only what is new since the model last
    # answered (the user's message, or the tool results), so a long
    # conversation is not stored again on every call; :full keeps the
    # system prompt and the whole history, as the ADK plugin does.
    def content_history=(value)
      unless CONTENT_HISTORY.include?(value)
        raise ArgumentError, "content_history must be one of #{CONTENT_HISTORY.inspect}, got #{value.inspect}"
      end
      @content_history = value
    end
  end
end
