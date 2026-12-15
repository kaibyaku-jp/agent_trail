# agent_trail [![CI](https://github.com/kaibyaku-jp/agent_trail/actions/workflows/ci.yml/badge.svg)](https://github.com/kaibyaku-jp/agent_trail/actions/workflows/ci.yml)

A Rails logger that writes LLM events in a format compatible with the
BigQuery Agent Analytics `agent_events` schema, so the same tables and SQL
work for Rails apps as for the official plugins.

> **Status:** early development. The gem is not on RubyGems yet and has not
> been tried against real BigQuery. The plan, in Japanese, is in
> [docs/concept.md](docs/concept.md).

## What it records

Rows in `agent_events`, as the ADK plugin writes them:

| What happened | Rows |
|---|---|
| A [RubyLLM](https://rubyllm.com) model call | `LLM_REQUEST`, then `LLM_RESPONSE` or `LLM_ERROR` |
| A tool call | `TOOL_STARTING`, then `TOOL_COMPLETED` or `TOOL_ERROR` |
| A run of a `RubyLLM::Agent` | `AGENT_STARTING`, then `AGENT_COMPLETED` or `AGENT_ERROR` |
| A `with_context` block that made calls | `INVOCATION_STARTING`, then `INVOCATION_COMPLETED` or `INVOCATION_ERROR` |

Each pair shares a span. The calls made in a `with_context` block share its
trace, and the block's invocation span is their parent. An agent's span sits
between them: the calls an agent makes are its children, and a subagent
(an agent given to another as a tool) is a child of the agent that ran it.
An agent run outside `with_context` is a trace of its own. Rows carry tokens,
latency, model, the agent's name, description and subagents, and your
session, user and prompt version.

Prompt and reply text, tool arguments and tool results are left out unless
you turn `capture_content` on; even then a request row keeps only the
messages that are new since the model last answered, unless you set
`content_history = :full`.

Rows are sent from a background thread in batches. If BigQuery is slow or
down, at most 10,000 rows or 50 MB wait in memory and the rest are dropped,
with a count in the log: recording never slows down or stops the app.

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

To record how long the model took to send its first chunk
(`time_to_first_token_ms`, the `ttft_ms` of the official views), wrap your
streaming block with `AgentTrail.stream`. RubyLLM does not report this time,
so it is left out for replies streamed any other way:

```ruby
chat.ask(message, &AgentTrail.stream { |chunk| broadcast(chunk.content) })
```

Credentials come from Application Default Credentials. Give the app only
what it needs to write rows: a custom role with `bigquery.tables.updateData`
and `bigquery.tables.get`, granted on the table. With it the app can stream
rows in but cannot read them back. Streaming inserts need no
`roles/bigquery.jobUser`, and `roles/bigquery.dataEditor` would also let the
app read and delete every stored prompt. Run `agent_trail:create_table` as a
separate identity with `roles/bigquery.dataEditor` on the dataset.

```sh
gcloud iam roles create agentTrailWriter --project=my-gcp-project \
  --permissions=bigquery.tables.updateData,bigquery.tables.get
bq add-iam-policy-binding \
  --member=serviceAccount:my-app@my-gcp-project.iam.gserviceaccount.com \
  --role=projects/my-gcp-project/roles/agentTrailWriter \
  my-gcp-project:agent_analytics.agent_events
```

A new grant can take a few minutes to reach every BigQuery server; until
then some inserts fail with `bigquery.tables.get denied`, and the writer
logs them.

Outside Google Cloud, use [Workload Identity Federation](https://cloud.google.com/iam/docs/workload-identity-federation)
rather than a service account key: point `GOOGLE_APPLICATION_CREDENTIALS` at
the credential configuration file it gives you, which holds no secret. On
AWS, googleauth (1.17) reads AWS credentials from the `AWS_ACCESS_KEY_ID`
environment variables or the EC2 instance metadata server only; it does not
read the credentials of an ECS task role, so on ECS and Fargate this does
not work yet.

## Privacy

- Without `capture_content`, no prompt, reply or exception message is
  stored: an `LLM_ERROR` row keeps only the exception class.
- `user_id`, `session_id` and `prompt_version` are stored as given. Pass an
  opaque ID rather than an email address.
- Jobs enqueued inside `with_context` carry those values in their serialized
  data, so they are visible in your queue backend (Redis, Solid Queue) and
  its dashboards.
- In the test environment nothing is sent unless an initializer sets
  `enabled = true`.
- At exit the app waits up to 10 seconds for buffered rows to be sent.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Please report security issues as
described in [SECURITY.md](SECURITY.md).

## License

Released under the [MIT License](LICENSE).

BigQuery is a trademark of Google LLC. This project is not affiliated with or endorsed by Google.
