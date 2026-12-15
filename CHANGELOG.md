# Changelog

All notable changes to this project are documented in this file. The format
is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the
project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

### Added

- Record RubyLLM chat calls as `LLM_REQUEST` / `LLM_RESPONSE` / `LLM_ERROR`
  rows in the BigQuery Agent Analytics `agent_events` format.
- `AgentTrail.with_context` to tie calls to a session, user and prompt
  version; ActiveJob jobs carry the context.
- Stream rows to BigQuery with `insert_async`; failures are logged, never
  raised.
- `rails agent_trail:create_table`.
- `content_history` (`:latest` by default, or `:full`) chooses which
  messages a request row keeps when `capture_content` is on.
- `sample_rate` keeps or drops whole conversations (traces).
