# frozen_string_literal: true

require "google/cloud/bigquery"
require "googleauth"
require "securerandom"
require "stringio"

# Runs only against real BigQuery, in a test project you can throw away:
#
#   AGENT_TRAIL_BQ_PROJECT=my-test-project \
#   AGENT_TRAIL_BQ_DATASET=agent_trail_test \
#   AGENT_TRAIL_BQ_WRITER=writer@my-test-project.iam.gserviceaccount.com \
#   bundle exec rspec spec/integration/bigquery_real_spec.rb
#
# Set up first, as an owner of the project (Application Default
# Credentials): the dataset; the table, with rails agent_trail:create_table;
# a custom role with only bigquery.tables.updateData and bigquery.tables.get,
# granted to the writer service account on the table; and roles/iam.serviceAccountTokenCreator
# for yourself on the writer, so these specs can act as it without a key.
RSpec.describe "agent_trail against real BigQuery", :bigquery do
  let(:project) { ENV["AGENT_TRAIL_BQ_PROJECT"] }
  let(:dataset_id) { ENV["AGENT_TRAIL_BQ_DATASET"] }
  let(:writer_email) { ENV["AGENT_TRAIL_BQ_WRITER"] }
  let(:table_id) { "agent_events" }

  before do
    if [project, dataset_id, writer_email].any? { |v| v.to_s.empty? }
      skip "set AGENT_TRAIL_BQ_PROJECT, AGENT_TRAIL_BQ_DATASET and AGENT_TRAIL_BQ_WRITER to run against BigQuery"
    end
  end

  let(:owner) { Google::Cloud::Bigquery.new(project_id: project) }

  # The writer service account, impersonated with the caller's credentials:
  # a short-lived token, as the app would get from its own credentials.
  let(:writer_bigquery) do
    source = Google::Auth.get_application_default(["https://www.googleapis.com/auth/cloud-platform"])
    token = Google::Auth::ImpersonatedServiceAccountCredentials.make_creds(
      source_credentials: source,
      impersonation_url: "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/#{writer_email}:generateAccessToken",
      scope: ["https://www.googleapis.com/auth/bigquery"]
    ).apply({}).fetch(:authorization).delete_prefix("Bearer ")
    credentials = Google::Cloud::Bigquery::Credentials.new(Signet::OAuth2::Client.new(access_token: token, expires_in: 3000))
    Google::Cloud::Bigquery.new(project_id: project, credentials: credentials)
  end
  let(:writer_table) { writer_bigquery.dataset(dataset_id, skip_lookup: true).table(table_id, skip_lookup: true) }

  let(:config) do
    AgentTrail::Configuration.new.tap do |c|
      c.project_id = project
      c.dataset_id = dataset_id
      c.agent_name = "integration_spec"
    end
  end
  let(:log) { StringIO.new }

  def rows_where(sql_condition)
    owner.query("SELECT * FROM `#{project}.#{dataset_id}.#{table_id}` WHERE #{sql_condition} ORDER BY timestamp, event_type")
  end

  it "records a conversation as the writer, with only tables.updateData and tables.get" do
    writer = AgentTrail::BigQueryWriter.new(config: config, table: writer_table, logger: Logger.new(log))
    subscriber = AgentTrail::RubyLLM::Subscriber.new(sink: writer, config: config, logger: Logger.new(log))
    trace_id = nil

    ActiveSupport::Notifications.subscribed(subscriber, AgentTrail::RubyLLM::Subscriber::EVENTS) do
      AgentTrail.with_context(session_id: "spec-#{SecureRandom.hex(4)}", user_id: "u-1", prompt_version: "spec-v1") do
        trace_id = AgentTrail::Context.current_run.trace_id
        ActiveSupport::Notifications.instrument("chat.ruby_llm", model: "m", input_messages: []) do |event|
          event[:tokens] = Struct.new(:input, :output).new(12, 3)
        end
        ActiveSupport::Notifications.instrument("tool_call.ruby_llm", tool_name: "lookup", tool_arguments: {}) do |event|
          event[:result] = "ok"
        end
      end
    end
    writer.close(timeout: 30)

    expect(log.string).not_to include("could not write")
    rows = rows_where("trace_id = '#{trace_id}'").to_a
    expect(rows.map { |r| r[:event_type] }).to contain_exactly(
      "LLM_REQUEST", "LLM_RESPONSE", "TOOL_STARTING", "TOOL_COMPLETED", "INVOCATION_STARTING", "INVOCATION_COMPLETED"
    )
    invocation_span = rows.find { |r| r[:event_type] == "INVOCATION_STARTING" }[:span_id]
    expect(rows.reject { |r| r[:event_type].start_with?("INVOCATION_") }.map { |r| r[:parent_span_id] }.uniq)
      .to eq([invocation_span])
    response = rows.find { |r| r[:event_type] == "LLM_RESPONSE" }
    expect(response[:content]).to include("usage")
  end

  it "does not let the writer read the table" do
    expect { writer_bigquery.query("SELECT 1 FROM `#{project}.#{dataset_id}.#{table_id}` LIMIT 1") }
      .to raise_error(Google::Cloud::PermissionDeniedError)
    expect { writer_table.data(max: 1).to_a }.to raise_error(Google::Cloud::PermissionDeniedError)
  end

  it "stores a row sent twice once, by its insertId" do
    call = AgentTrail::LlmCall.new(model: "m", started_at: Time.now - 1, finished_at: Time.now, input_tokens: 1,
      output_tokens: 1, trace_id: SecureRandom.hex(16))
    rows = AgentTrail::RowBuilder.new(config: config, context: {}).rows_for(call)
    2.times do
      writer = AgentTrail::BigQueryWriter.new(config: config, table: writer_table, logger: Logger.new(log))
      writer.call(rows)
      writer.close(timeout: 30)
    end

    counts = rows_where("trace_id = '#{call.trace_id}'").map { |r| r[:event_id] }.tally
    expect(counts).to eq(rows.to_h { |r| [r["event_id"], 1] })
  end
end
