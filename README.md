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
reply text are left out unless you turn `capture_content` on.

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
