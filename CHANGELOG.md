# Changelog

All notable changes to this project are documented in this file. The format
is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the
project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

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
