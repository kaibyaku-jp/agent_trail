# frozen_string_literal: true

module AgentTrail
  # Wires agent_trail into a Rails app:
  #
  # - every ActiveJob job carries the with_context values (JobContext);
  # - each request and job ends with no agent left open on its thread;
  # - after the app's initializers ran, RubyLLM calls are recorded to
  #   BigQuery (AgentTrail.start), unless config.enabled is false, which is
  #   the default in the test environment;
  # - rails agent_trail:create_table creates the table.
  class Railtie < ::Rails::Railtie
    # Tests never write to BigQuery unless an initializer turns it on.
    initializer "agent_trail.defaults", before: :load_config_initializers do
      AgentTrail.config.enabled = false if Rails.env.test?
    end

    initializer "agent_trail.executor" do |app|
      app.executor.to_complete { AgentTrail::Context.clear_agents }
    end

    initializer "agent_trail.active_job" do
      ActiveSupport.on_load(:active_job) { include AgentTrail::JobContext }
    end

    config.after_initialize do
      AgentTrail.start(logger: Rails.logger)
    end

    rake_tasks do
      load File.expand_path("tasks/agent_trail.rake", __dir__)
    end
  end
end
