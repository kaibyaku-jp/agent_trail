# frozen_string_literal: true

module AgentTrail
  # Settings from config/initializers. Defaults keep prompt and response text
  # out of the log, so recording content has to be turned on on purpose.
  class Configuration
    attr_accessor :project_id, :dataset_id, :table_id, :agent_name, :capture_content, :redact, :enabled
    attr_reader :sample_rate

    def initialize
      @project_id = nil
      @dataset_id = nil
      @table_id = "agent_events"
      @agent_name = nil
      @capture_content = false
      @redact = nil
      @sample_rate = 1.0
      @enabled = true
    end

    def sample_rate=(rate)
      unless rate.is_a?(Numeric) && rate >= 0 && rate <= 1
        raise ArgumentError, "sample_rate must be a number from 0 to 1, got #{rate.inspect}"
      end
      @sample_rate = rate.to_f
    end
  end
end
