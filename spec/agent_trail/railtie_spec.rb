# frozen_string_literal: true

require "open3"
require "rbconfig"

# Boots a minimal Rails app in a child process, so Rails' global state
# stays out of the other specs.
RSpec.describe "AgentTrail::Railtie" do
  def boot(initializer)
    script = <<~RUBY
      require "rails"
      require "active_job/railtie"
      require "agent_trail"

      class TestApp < Rails::Application
        config.root = #{Dir.mktmpdir.inspect}
        config.eager_load = false
        config.logger = Logger.new($stderr)
        config.secret_key_base = "test"
      end
      #{initializer}
      TestApp.initialize!
      TestApp.load_tasks

      class ApplicationJob < ActiveJob::Base
        include AgentTrail::JobContext
      end

      puts({
        job_context: ActiveJob::Base.include?(AgentTrail::JobContext),
        perform_callbacks: ApplicationJob.__callbacks[:perform].count,
        listening: ActiveSupport::Notifications.notifier.listening?("chat.ruby_llm"),
        task: Rake::Task.task_defined?("agent_trail:create_table")
      }.inspect)
    RUBY
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", script)
    raise "app failed to boot:\n#{err}" unless status.success?

    [eval(out), err] # standard:disable Security/Eval
  end

  it "carries the context into jobs, records RubyLLM calls and adds the task" do
    result, = boot('AgentTrail.configure { |c| c.project_id = "p"; c.dataset_id = "analytics" }')

    expect(result).to eq(job_context: true, perform_callbacks: 1, listening: true, task: true)
  end

  it "records nothing when disabled in an initializer" do
    result, err = boot("AgentTrail.configure { |c| c.enabled = false }")

    expect(result).to include(job_context: true, listening: false, task: true)
    expect(err).not_to include("not recording")
  end
end
