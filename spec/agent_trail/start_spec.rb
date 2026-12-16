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

  context "with the anthropic gem loaded" do
    before do
      require "anthropic"
      AgentTrail.configure { |c| c.dataset_id = "analytics" }
    end

    it "says how to record its clients when the app sets up no OpenTelemetry SDK" do
      allow(AgentTrail::Anthropic).to receive(:attach).and_return(false)
      AgentTrail.start(logger: logger)

      expect(log.string).to include("AgentTrail::Anthropic.tracer_provider")
    end

    it "says nothing when the processor is on the app's provider" do
      allow(AgentTrail::Anthropic).to receive(:attach).and_return(true)
      AgentTrail.start(logger: logger)

      expect(log.string).to be_empty
    end
  end

  it "warns and does nothing without a dataset" do
    expect(AgentTrail.start(logger: logger)).to be(false)
    expect(listening?).to be(false)
    expect(log.string).to include("set AgentTrail.config.dataset_id")
  end
end
