# frozen_string_literal: true

require "stringio"

RSpec.describe "AgentTrail.start" do
  let(:log) { StringIO.new }
  let(:logger) { Logger.new(log) }

  after do
    AgentTrail.stop
    AgentTrail.reset_config!
  end

  def listening?
    ActiveSupport::Notifications.notifier.listening?("chat.ruby_llm")
  end

  it "subscribes a BigQuery writer once" do
    AgentTrail.configure { |c| c.dataset_id = "analytics" }

    expect(AgentTrail.start(logger: logger)).to be(true)
    expect(AgentTrail.start(logger: logger)).to be(false)
    expect(listening?).to be(true)
    # The event subscriber, and the listener that hears the call's start.
    expect(ActiveSupport::Notifications.notifier.listeners_for("chat.ruby_llm").size).to eq(2)
    expect(ActiveSupport::Notifications.notifier.listeners_for("agent.ruby_llm").size).to eq(1)
  end

  it "unsubscribes on stop, and can start again" do
    AgentTrail.configure { |c| c.dataset_id = "analytics" }
    AgentTrail.start(logger: logger)
    AgentTrail.stop

    expect(listening?).to be(false)
    expect(AgentTrail.start(logger: logger)).to be(true)
  end

  it "does nothing when disabled" do
    AgentTrail.configure do |c|
      c.dataset_id = "analytics"
      c.enabled = false
    end

    expect(AgentTrail.start(logger: logger)).to be(false)
    expect(listening?).to be(false)
  end

  it "warns and does nothing without a dataset" do
    expect(AgentTrail.start(logger: logger)).to be(false)
    expect(listening?).to be(false)
    expect(log.string).to include("set AgentTrail.config.dataset_id")
  end
end
