# frozen_string_literal: true

require "google/cloud/bigquery"
require "googleauth"
require "stringio"

# Real BigQuery, in a test project you can throw away:
#
#   AGENT_TRAIL_BQ_PROJECT=my-test-project \
#   AGENT_TRAIL_BQ_DATASET=agent_trail_test \
#   AGENT_TRAIL_BQ_WRITER=writer@my-test-project.iam.gserviceaccount.com \
#   bundle exec rspec spec/integration/bigquery_real_spec.rb spec/integration/readme_queries_spec.rb
#
# Set up first, as an owner of the project (Application Default
# Credentials): the dataset; the table, with rails agent_trail:create_table;
# a custom role with only bigquery.tables.updateData and bigquery.tables.get,
# granted to the writer service account on the table; and roles/iam.serviceAccountTokenCreator
# for yourself on the writer, so these specs can act as it without a key.
RSpec.shared_context "real BigQuery" do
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

  # Records what the block instruments as the writer would in an app, and
  # waits until the rows are in BigQuery.
  def record(&block)
    writer = AgentTrail::BigQueryWriter.new(config: config, table: writer_table, logger: Logger.new(log))
    subscriber = AgentTrail::RubyLLM::Subscriber.new(sink: writer, config: config, logger: Logger.new(log))
    ActiveSupport::Notifications.subscribed(subscriber, AgentTrail::RubyLLM::Subscriber::EVENTS, &block)
    writer.close(timeout: 30)
    expect(log.string).not_to include("could not write")
  end
end
