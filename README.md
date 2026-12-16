# agent_trail [![CI](https://github.com/kaibyaku-jp/agent_trail/actions/workflows/ci.yml/badge.svg)](https://github.com/kaibyaku-jp/agent_trail/actions/workflows/ci.yml)

Every step your agents take, in one table.

agent_trail records what the LLM features of a Rails app do (agent runs,
model calls, tool calls) to BigQuery, in the `agent_events` format of
Google's [BigQuery Agent Analytics](https://docs.cloud.google.com/bigquery/docs/bigquery-agent-analytics).
The tables, views and SQL written for the
[official ADK plugin](https://adk.dev/integrations/bigquery-agent-analytics/)
work on Rails apps unchanged.

> **Status:** beta. It has been run against real BigQuery and real RubyLLM;
> the real anthropic and openai gems have been run against local stand-ins
> of their APIs.
> Until 1.0 minor versions may change how things work;
> [CHANGELOG.md](CHANGELOG.md) says what changed. The design, in Japanese,
> is in [docs/concept.md](docs/concept.md).


## Features

### Same Table as the Official Plugin

The same columns, partitioning and clustering as the ADK plugin's
`agent_events`, so its views and dashboards read Rails apps' rows too:
tokens (cached and thinking included), latency, time to first token,
model, tools and errors.

### Agents, Not Just Calls

A conversation, the agents in it, their subagents and every model and tool
call are spans of one trace, so you can see which agent was slow, failed or
cost the most.

### Hooks In, Changes Nothing

It listens to RubyLLM's ActiveSupport::Notifications events and reads the
anthropic gem's OpenTelemetry spans, with no patches to either gem or to
Rails. The openai gem has no such events, so agent_trail puts a module in
front of the one method every call goes through, and leaves what the gem
sends and returns as it was. Your code changes only where you name a
session, user or prompt version, and jobs enqueued inside carry them along.

### Never Slows the App

Rows go to BigQuery from a background thread, in batches. If BigQuery is
slow or down, a bounded buffer fills and the rest is dropped and counted:
recording never blocks or raises.

### Private by Default

Prompts, replies, tool arguments and error messages are left out unless you
turn `capture_content` on, and the app needs only permission to write rows,
not to read them.


## Supported Versions

* Ruby 3.3, 3.4, 4.0

* Rails (or ActiveSupport) 7.1 or later, tested on 7.1, 7.2, 8.0 and 8.1

* RubyLLM 2.2, tested against 2.2.3

* The anthropic gem (Anthropic's official SDK) 2.21 or later, with
  opentelemetry-sdk, tested against 2.21.0

* The openai gem (OpenAI's official SDK), tested against 1.14.0. The
  ruby-openai gem is a different library and is not recorded


## What It Records

Rows in `agent_events`, as the ADK plugin writes them:

| What happened | Rows |
|---|---|
| A [RubyLLM](https://rubyllm.com) model call | `LLM_REQUEST`, then `LLM_RESPONSE` or `LLM_ERROR` |
| A tool call | `TOOL_STARTING`, then `TOOL_COMPLETED` or `TOOL_ERROR` |
| A run of a `RubyLLM::Agent`, or of the anthropic or openai gem's tool runner | `AGENT_STARTING`, then `AGENT_COMPLETED` or `AGENT_ERROR` |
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
down, at most 10,000 rows or 10 MB wait in memory and the rest are dropped,
with a count in the log: recording never slows down or stops the app.


## Installation

Put this in your Gemfile:

```ruby
gem "agent_trail"
```

In a Rails app that is all the wiring: the Railtie starts recording after
the app boots, and RubyLLM's own Railtie sends its events through
ActiveSupport::Notifications. Elsewhere, do both yourself, after the
configuration below:

```ruby
RubyLLM.config.instrumenter = ActiveSupport::Notifications
AgentTrail.start
```

Then configure it:

```ruby
# config/initializers/agent_trail.rb
AgentTrail.configure do |config|
  config.project_id = "my-gcp-project"   # or GOOGLE_CLOUD_PROJECT
  config.dataset_id = "agent_analytics"
  # config.capture_content = true            # store prompt and reply text
  # config.redact = ->(text) { text.gsub(/\S+@\S+/, "[email]") }
  # config.sample_rate = 0.1                 # keep 10% of conversations
  # config.max_pending_bytes = 5_000_000      # rows held while BigQuery is down
end
```

Create the dataset, then the table, partitioned and clustered like the
official plugin's:

```sh
bq mk --dataset --location=US my-gcp-project:agent_analytics
bin/rails agent_trail:create_table
```


## Recording Conversations

Tie calls to a conversation:

```ruby
AgentTrail.with_context(session_id: conversation.id, user_id: current_user.id,
                        prompt_version: "support-v12") do
  RubyLLM.chat.ask(message)
  SummarizeJob.perform_later(conversation)  # the job's calls join the same trace
end
```

### With the anthropic Gem

Calls made with the anthropic gem, Anthropic's official SDK, are recorded
from the OpenTelemetry spans the gem makes itself: model calls, streams with
their time to first token, and the tool runner as an agent with its calls
and tool runs, from `Anthropic::Client` and from its Bedrock, Vertex and
other clients. `with_context` ties them to a conversation the same way. A
call belongs to the block it started in, so a stream read after the block,
or while another user's block runs, is still recorded as the first user's.

The gem makes spans only through an OpenTelemetry SDK, so add
`opentelemetry-sdk` to your Gemfile. If the app already sets up
OpenTelemetry (`OpenTelemetry::SDK.configure`) before agent_trail starts,
nothing else is needed. Otherwise, give the client agent_trail's own tracer
provider, which sends nowhere else:

```ruby
client = Anthropic::Client.new(
  open_telemetry: {
    tracer_provider: AgentTrail::Anthropic.tracer_provider,
    traces: {content_mode: :content}  # only with capture_content
  }
)
```

The gem puts prompt and reply text on its spans only with
`content_mode: :content`. Error rows keep the error type the gem reports,
such as `overloaded_error`, and, for a tool that failed, what the tool said
when `capture_content` is on. Response and error rows also keep Anthropic's
`request_id`, which its support asks for, and how many times the client
retried (`retries`), a sign of rate limits.

On the app's own provider its sampler decides first: a call in a trace it
drops is not recorded, whatever `sample_rate` says. agent_trail's provider
keeps every span, and ignores the `OTEL_` variables that limit or sample
the app's own tracing, so `sample_rate` alone decides. If the app's
OpenTelemetry cuts long attributes, the text that is left is kept and the
row is marked `is_truncated`.

### With the openai Gem

Calls made with the openai gem, OpenAI's official SDK, are recorded too:
chat completions and the Responses API, streams with their time to first
token, and the chat tool runner (`run_tools`) as an agent with its calls
and tool runs. Nothing needs setting up: when the gem is loaded,
`AgentTrail.start` puts a module in front of `OpenAI::Client#request`,
which every call goes through, and one in front of the tool runner. Other
endpoints, such as embeddings, pass by untouched. An app that loads the
gem after agent_trail starts calls `AgentTrail::OpenAI.install`.

As with the anthropic gem, a call belongs to the `with_context` block it
started in, so a stream read later, or in another user's block, is still
recorded as the first user's. A stream is recorded when it ends: read to
the end, left early, or failed, and, from `stream_raw`, also when closed
unread. A stream from the gem's `stream` helpers that is closed before its
end, and one that is never read or closed, is not recorded. Response and
error rows keep the `request_id` and how many times the client retried; the
app's own `on_call_finished` is still called. A call stopped by a timeout or
an interrupt is recorded as an error.

The API sends the token counts of a streamed chat completion only when
asked, so pass `stream_options: {include_usage: true}` to have them
recorded; agent_trail says so once when they are missing. With
`capture_content`, images, audio and files in a prompt are kept as their
type only, such as `[image_url]`, never their data.

### Time to First Token

To record how long the model took to send its first chunk
(`time_to_first_token_ms`, the `ttft_ms` of the official views), wrap your
streaming block with `AgentTrail.stream`. RubyLLM does not report this time,
so it is left out for replies streamed any other way:

```ruby
chat.ask(message, &AgentTrail.stream { |chunk| broadcast(chunk.content) })
```


## Asking Questions

The rows are an ordinary BigQuery table: query it with SQL, or point Looker
Studio or a notebook at it. The queries below read the table alone, so they
need none of the official plugin's views; they read the columns the way the
[official guide](https://adk.dev/integrations/bigquery-agent-analytics/)'s
own queries do, and that guide has many more. Each reads only the last 7
days: the table is partitioned by day, so the `timestamp` filter keeps
BigQuery from scanning, and billing, older partitions.

Tokens by user and model, to see what each user costs (input and output
tokens are priced differently):

```sql
SELECT
  user_id,
  JSON_VALUE(attributes, '$.model_version') AS model,
  COUNT(*) AS responses,
  SUM(CAST(JSON_VALUE(content, '$.usage.prompt') AS INT64)) AS input_tokens,
  SUM(CAST(JSON_VALUE(content, '$.usage.completion') AS INT64)) AS output_tokens
FROM `my-gcp-project.agent_analytics.agent_events`
WHERE event_type = 'LLM_RESPONSE'
  AND timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY)
GROUP BY user_id, model
ORDER BY output_tokens DESC
```

Prompt versions side by side, to see whether a new prompt fails less, uses
fewer tokens or answers faster than the old one:

```sql
SELECT
  JSON_VALUE(attributes, '$.prompt_version') AS prompt_version,
  COUNTIF(event_type = 'LLM_RESPONSE') AS responses,
  COUNTIF(event_type = 'LLM_ERROR') AS errors,
  AVG(CAST(JSON_VALUE(content, '$.usage.total') AS INT64)) AS avg_tokens,
  APPROX_QUANTILES(IF(event_type = 'LLM_RESPONSE',
    CAST(JSON_VALUE(latency_ms, '$.total_ms') AS INT64), NULL), 100)[OFFSET(95)] AS p95_ms
FROM `my-gcp-project.agent_analytics.agent_events`
WHERE event_type IN ('LLM_RESPONSE', 'LLM_ERROR')
  AND timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY)
GROUP BY prompt_version
ORDER BY prompt_version
```

Tools that fail most often, and how long they take:

```sql
SELECT
  JSON_VALUE(content, '$.tool') AS tool,
  COUNT(*) AS calls,
  COUNTIF(event_type = 'TOOL_ERROR') AS errors,
  ROUND(SAFE_DIVIDE(COUNTIF(event_type = 'TOOL_ERROR'), COUNT(*)), 3) AS error_rate,
  AVG(CAST(JSON_VALUE(latency_ms, '$.total_ms') AS INT64)) AS avg_ms
FROM `my-gcp-project.agent_analytics.agent_events`
WHERE event_type IN ('TOOL_COMPLETED', 'TOOL_ERROR')
  AND timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY)
GROUP BY tool
ORDER BY errors DESC
```

These columns are stored even without `capture_content`. A spec runs each
query in this section against rows agent_trail wrote to real BigQuery
(`spec/integration/readme_queries_spec.rb`).

### Alongside OpenTelemetry

agent_trail does not replace OpenTelemetry tracing. A tracing backend such
as Cloud Trace shows one request as a timeline, with the HTTP and database
work around each model call; this table is for SQL across many
conversations and users, such as cost, error rates and prompt versions. Use
both if you need both. Like the official plugin, agent_trail writes no
spans of its own, so nothing is recorded twice.

Like the official plugin, it takes the trace ID of the current
OpenTelemetry span: when a `with_context` block, or a call or agent run
outside one, starts inside a span, its rows carry that span's trace ID, so
a slow request found in Cloud Trace leads to its rows by `trace_id`, and a
row leads back to its trace. Outside any span, or when the app does not
load OpenTelemetry, agent_trail makes a trace ID of its own. Jobs enqueued
inside the block keep the trace ID of the request that enqueued them.

One span holds one trace ID, so every block that starts inside the same
span shares it; they still have separate `invocation_id`s. `sample_rate`
follows the trace ID, so it keeps or drops all the blocks of one request
together.

## Granting Access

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

### Outside Google Cloud

Use [Workload Identity Federation](https://cloud.google.com/iam/docs/workload-identity-federation)
rather than a service account key: point `GOOGLE_APPLICATION_CREDENTIALS` at
the credential configuration file it gives you, which holds no secret.

On AWS ECS and Fargate, that alone is not enough: googleauth (1.17) reads AWS
credentials from the `AWS_ACCESS_KEY_ID` environment variables or the EC2
instance metadata server only, not from the task role. Load the file with
`AgentTrail::EcsCredentials`, which reads the task role's credentials from
the container credentials endpoint as the AWS SDKs do (EKS Pod Identity
too):

```ruby
AgentTrail.configure do |c|
  c.credentials = AgentTrail::EcsCredentials.load("config/gcp-wif.json")
end
```

`config.credentials` takes any credentials google-cloud-bigquery accepts,
when agent_trail should not use the app's Application Default Credentials.


## Performance

Measured with [bench/run.rb](bench/run.rb) on an Apple M5, Ruby 3.4,
RubyLLM 2.2.3. It runs the real RubyLLM against a local fake model server,
so the numbers are agent_trail's own cost, not a model's.

**On the request.** The thread that called the model spends about 0.3 ms
in agent_trail for one agent turn of 14 rows (two model calls, a sub-agent
and its call, a tool call), with or without `capture_content`, and about
0.1 ms for one call at the end of a 40-message conversation. Counting
ActiveSupport::Notifications' own work, a whole turn takes 0.3 to 0.9 ms
longer. A model call takes hundreds of milliseconds or more.

**While BigQuery is down.** Rows wait in a buffer of at most 10,000 rows
and 10 MB of row data, and the rest is dropped at under 5 µs a row, with
one log line a minute. In a test that kept BigQuery hanging while 800,000
rows came in, the buffer held steady and the process grew by (five runs
each):

| Rows | Rows held | Process growth |
| --- | --- | --- |
| about 1 KB (short replies) | 10,000 (the row limit) | 33 to 37 MB |
| with replies of about 20 KB | 1,950 (the 10 MB limit) | 38 to 82 MB |

Ruby's objects take more room than the row data, and the memory allocator
keeps some of the memory freed by the rows it dropped, more in some runs
than in others. The growth levels off; it is not a leak. Up to 0.1.1 the
bytes limit was 50 MB, and the second test grew by 124 to 129 MB. Set
`config.max_pending_rows` and `config.max_pending_bytes` to hold more
rows through a longer outage, or to use less memory.

**At exit.** `AgentTrail.stop`, which runs at exit, sends what is
buffered and waits up to 10 seconds. From the machine above, BigQuery took
about 0.2 s for each insertAll of 500 rows, so even a full buffer of 10,000
rows was sent in about 4 s. Usually the buffer holds only the last few
seconds of rows. If BigQuery hangs, exit is delayed by the full 10
seconds and the buffered rows are lost.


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


## Questions, Feedback

Open an issue on GitHub. Report security problems privately as described in
[SECURITY.md](SECURITY.md).


## Contributing to agent_trail

Fork, fix, then send a pull request. [CONTRIBUTING.md](CONTRIBUTING.md) has the
details.

```sh
% nix develop          # or use Ruby 3.3+ without Nix
% bundle install
% bundle exec rake
```


## Copyright

Copyright (c) 2026- KAIBYAKU K.K. Released under the [MIT License](LICENSE).

BigQuery is a trademark of Google LLC. This project is not affiliated with or endorsed by Google.
