# Changelog

All notable changes to this project are documented in this file. The format
is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the
project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

## 0.5.0 - 2026-12-16

### Added

- The openai gem's chat tool runner (`run_tools`) as an agent:
  `AGENT_STARTING` and `AGENT_COMPLETED` (or `AGENT_ERROR`) around the
  loop, with its calls and each tool it runs (`TOOL_STARTING` and
  `TOOL_COMPLETED`, or `TOOL_ERROR`) under the agent's span. Tool
  arguments, results and the system prompt are kept only with
  `capture_content`.

## 0.4.0 - 2026-12-16

### Added

- Calls made with the openai gem, OpenAI's official SDK: chat completions
  and the Responses API, streams included, and each call of the chat tool
  runner (`AgentTrail::OpenAI`). `AgentTrail.start` puts a module in front
  of `OpenAI::Client#request` when the gem is loaded. A call belongs to the
  `with_context` block it started in, even when its stream is read later.

## 0.3.0 - 2026-12-16

### Added

- Calls made with the anthropic gem, from the OpenTelemetry spans the gem
  makes: model calls (streams included), and its tool runner as an agent
  with its calls and tool runs (`AgentTrail::Anthropic`). A call belongs to
  the `with_context` block it started in, even when its stream is read
  later. The gem's Bedrock, Vertex and other clients are recorded too.
- `request_id` and `retries` in the attributes of `LLM_RESPONSE` and
  `LLM_ERROR` rows, when the client library reports them (the anthropic
  gem does).

## 0.2.0 - 2026-12-16

### Changed

- The writer holds at most 10 MB of rows while BigQuery is down, down
  from 50 MB. In the README's outage test a process grew by up to 129 MB
  at 50 MB, and grows by 38 to 82 MB now.

### Added

- `config.max_pending_rows` and `config.max_pending_bytes`, so an app
  started by the Railtie can set how much the writer holds while BigQuery
  is down.
- `bench/run.rb` and a Performance section in the README with what it
  measured.

## 0.1.1 - 2026-12-16

### Fixed

- A job read back from the queue without a context could run with the
  context of another user's request that was still running on the thread
  that created the job runner's thread; it now runs with none, and outside
  any agent the thread inherited.
- A job run in the block that enqueued it (`perform_now`, or the inline
  adapter) left the block without `INVOCATION_*` rows; a block that only
  enqueues a job now writes them too, so the job's rows have their parent.
- In Rails, an agent left open because another listener's start raised no
  longer takes the calls of later requests on the same thread.
- A value with bytes that are not UTF-8, such as a `session_id`, failed the
  whole insertAll request with every row in it; every column is now valid
  UTF-8, and NaN or Infinity is written as a string.
- With `capture_content`, `redact` now also sees numbers, such as a card
  number sent as a JSON number in tool arguments, and hash keys.
- `sample_rate` kept or dropped every conversation for long stretches when
  trace IDs begin with a timestamp, as AWS X-Ray's do; it now reads their
  random end.
- Dropped rows counted in the last minute before rows stopped dropping, or
  before close, are now logged.
- The writer thread no longer keeps the first request's context and agent,
  with its chat, in memory for the life of the process.
- Rows are sized as the insertAll request carries them, so a batch can no
  longer exceed BigQuery's 10 MB request limit.
- `AgentTrail::EcsCredentials` reads IPv6 endpoints, as EKS Pod Identity
  sets on IPv6 clusters, and sends the authorization token over plain http
  only to loopback, ECS or EKS addresses, as the AWS SDKs do.
- A `with_context` block stopped by an exception outside `StandardError`,
  such as `Interrupt`, is recorded as `INVOCATION_ERROR`.

## 0.1.0 - 2026-12-16

The first release.

### Added

- Record RubyLLM chat calls as `LLM_REQUEST` / `LLM_RESPONSE` / `LLM_ERROR`
  rows in the BigQuery Agent Analytics `agent_events` format.
- `AgentTrail.with_context` to tie calls to a session, user and prompt
  version; ActiveJob jobs carry the context.
- Stream rows to BigQuery with `insert_async`; failures are logged, never
  raised.
- `rails agent_trail:create_table`.
- Record RubyLLM tool calls as `TOOL_STARTING` / `TOOL_COMPLETED` /
  `TOOL_ERROR` rows, and each `with_context` block that made calls as
  `INVOCATION_STARTING` / `INVOCATION_COMPLETED` / `INVOCATION_ERROR`, the
  parent span of its calls.
- Take the `agent` column from a RubyLLM agent's name when there is one.
- Record each run of a `RubyLLM::Agent` (RubyLLM's `agent.ruby_llm` event)
  as `AGENT_STARTING` / `AGENT_COMPLETED` / `AGENT_ERROR`, the parent span of
  the calls the agent makes; a subagent is a child of the agent that ran it.
- `AgentTrail.stream` wraps a streaming block so `LLM_RESPONSE` rows get
  `time_to_first_token_ms`, which RubyLLM does not report.
- Record cached and thinking tokens, the offered tools and the model
  settings (temperature, max output tokens), which the official views read.
- `content_history` (`:latest` by default, or `:full`) chooses which
  messages a request row keeps when `capture_content` is on.
- `sample_rate` keeps or drops whole conversations (traces).
- `config.credentials` to authenticate to BigQuery with other than the
  Application Default Credentials, and `AgentTrail::EcsCredentials` for
  Workload Identity Federation from AWS ECS and Fargate task roles.
- Take the trace ID of the current OpenTelemetry span, as the official
  plugin does, so rows join to the app's traces by `trace_id`; a new one
  outside any span or without OpenTelemetry.

### Fixed

- The prompt token count now includes tokens served from the prompt cache,
  as the ADK plugin's does. RubyLLM reports only uncached input, so prompt
  counts and cache hit rates were too low for apps that use caching.

### Security

- A context no longer outlives its `with_context` block in threads started
  inside it, so a pooled thread cannot tag later calls with another user.
  A job without a context runs with none, whatever its thread inherited.
- Without `capture_content`, `LLM_ERROR` rows keep only the exception class.
- The writer's buffer is also limited by bytes (`max_pending_bytes`, 50 MB).
