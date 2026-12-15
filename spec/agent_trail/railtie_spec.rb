# frozen_string_literal: true

require "open3"
require "fileutils"
require "json"
require "rbconfig"
require "tmpdir"

# Boots a minimal Rails app in a child process, so Rails' global state
# stays out of the other specs.
RSpec.describe "AgentTrail::Railtie" do
  # Boots with the given code as config/initializers/agent_trail.rb, the
  # way an app configures the gem, in the given Rails environment.
  def boot(initializer, env: "development")
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, "config/initializers"))
      File.write(File.join(root, "config/initializers/agent_trail.rb"), initializer)
      script = <<~RUBY
        require "json"
        require "rails"
        require "active_job/railtie"
        require "agent_trail"

        Rails.env = #{env.inspect}
        class TestApp < Rails::Application
          config.root = #{root.inspect}
          config.eager_load = false
          config.logger = Logger.new($stderr)
          config.secret_key_base = "test"
        end
        TestApp.initialize!
        TestApp.load_tasks

        class ApplicationJob < ActiveJob::Base
          include AgentTrail::JobContext
        end

        AgentTrail::Context.start_agent("LeftOpen", Object.new)
        TestApp.executor.wrap {}

        puts JSON.generate(
          agents_cleared: AgentTrail::Context.current_run.nil?,
          job_context: ActiveJob::Base.include?(AgentTrail::JobContext),
          # Rails before 8.1 adds callbacks of its own, for time zone and locale.
          perform_callbacks: ApplicationJob.__callbacks[:perform].count { |c| c.filter.is_a?(Proc) && c.filter.source_location.first.end_with?("agent_trail/job_context.rb") },
          listening: ActiveSupport::Notifications.notifier.listening?("chat.ruby_llm"),
          task: Rake::Task.task_defined?("agent_trail:create_table")
        )
      RUBY
      out, err, status = Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", script)
      raise "app failed to boot:\n#{err}" unless status.success?

      [JSON.parse(out.lines.last, symbolize_names: true), err]
    end
  end

  it "carries the context into jobs, closes agents left open by a request, records RubyLLM calls and adds the task" do
    result, = boot('AgentTrail.configure { |c| c.project_id = "p"; c.dataset_id = "analytics" }')

    expect(result).to eq(agents_cleared: true, job_context: true, perform_callbacks: 1, listening: true, task: true)
  end

  it "records nothing in the test environment unless an initializer turns it on" do
    result, = boot('AgentTrail.configure { |c| c.dataset_id = "analytics" }', env: "test")
    expect(result).to include(listening: false)

    result, = boot('AgentTrail.configure { |c| c.project_id = "p"; c.dataset_id = "analytics"; c.enabled = true }',
      env: "test")
    expect(result).to include(listening: true)
  end

  it "records nothing when disabled in an initializer" do
    result, err = boot("AgentTrail.configure { |c| c.enabled = false }")

    expect(result).to include(job_context: true, listening: false, task: true)
    expect(err).not_to include("not recording")
  end
end
