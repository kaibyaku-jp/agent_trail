# agent_trail [![CI](https://github.com/kaibyaku-jp/agent_trail/actions/workflows/ci.yml/badge.svg)](https://github.com/kaibyaku-jp/agent_trail/actions/workflows/ci.yml)

A Rails logger that writes LLM events in a format compatible with the
BigQuery Agent Analytics `agent_events` schema, so the same tables and SQL
work for Rails apps as for the official plugins.

> **Status:** early development. The gem is not on RubyGems yet and has not
> been tried against real BigQuery. The plan, in Japanese, is in
> [docs/concept.md](docs/concept.md).

## What it records

Every [RubyLLM](https://rubyllm.com) chat call becomes two rows in
`agent_events`: `LLM_REQUEST` and `LLM_RESPONSE` (or `LLM_ERROR`), with
tokens, latency, model and your session, user and prompt version. Prompt and
reply text are left out unless you turn `capture_content` on; even then a
request row keeps only the messages that are new since the model last
answered, unless you set `content_history = :full`.

Rows are sent from a background thread in batches. If BigQuery is slow or
down, at most 10,000 rows wait in memory and the rest are dropped, with a
count in the log: recording never slows down or stops the app.

## Usage

```ruby
# Gemfile
gem "agent_trail", github: "kaibyaku-jp/agent_trail"
```

```ruby
# config/initializers/agent_trail.rb
AgentTrail.configure do |config|
  config.project_id = "my-gcp-project"   # or GOOGLE_CLOUD_PROJECT
  config.dataset_id = "agent_analytics"
  config.enabled = !Rails.env.test?
  # config.capture_content = true            # store prompt and reply text
  # config.redact = ->(text) { text.gsub(/\S+@\S+/, "[email]") }
  # config.sample_rate = 0.1                 # keep 10% of conversations
end
```

Create the dataset, then the table, partitioned and clustered like the
official plugin's:

```sh
bq mk --dataset --location=US my-gcp-project:agent_analytics
bin/rails agent_trail:create_table
```

Tie calls to a conversation:

```ruby
AgentTrail.with_context(session_id: conversation.id, user_id: current_user.id,
                        prompt_version: "support-v12") do
  RubyLLM.chat.ask(message)
  SummarizeJob.perform_later(conversation)  # the job's calls join the same trace
end
```

Credentials come from Application Default Credentials. The app needs
`roles/bigquery.jobUser` on the project and `roles/bigquery.dataEditor` on
the dataset.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Please report security issues as
described in [SECURITY.md](SECURITY.md).

## License

Released under the [MIT License](LICENSE).

BigQuery is a trademark of Google LLC. This project is not affiliated with or endorsed by Google.
