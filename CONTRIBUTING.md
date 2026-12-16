# Contributing

Thank you for helping with agent_trail. Bug reports, ideas and pull requests
are all welcome.

[docs/concept.md](docs/concept.md) (in Japanese) describes what agent_trail
is meant to do and why. Discussion of the design in issues is as welcome as
code.

## Setting up

The repository has a Nix flake with the Ruby and Bundler used in development:

```sh
nix develop   # or `direnv allow` if you use direnv
bundle install
```

Without Nix, use Ruby 3.3 or later and run `bin/setup`.

## Running the checks

```sh
bundle exec rake          # all specs and lint (standard)
bundle exec rake build    # build the gem into pkg/
bundle exec rspec spec/agent_trail_spec.rb  # one spec file
```

CI runs the same commands on Ruby 3.3, 3.4 and 4.0 with the Rails in
`Gemfile.lock`, and on Ruby 3.3 with each older Rails in `gemfiles/`:

```sh
BUNDLE_GEMFILE=gemfiles/rails_7_1.gemfile bundle install
BUNDLE_GEMFILE=gemfiles/rails_7_1.gemfile bundle exec rspec
```

`spec/integration/ruby_llm_spec.rb` runs the real RubyLLM gem against a
local fake of the OpenAI API (`spec/support/fake_openai.rb`), so it needs no
key or network and runs with the other specs.
`spec/integration/anthropic_spec.rb` does the same for the anthropic gem,
with `spec/support/fake_anthropic.rb`, and `spec/integration/openai_spec.rb`
for the openai gem, with the same fake OpenAI server.

With an Anthropic API key, `bench/anthropic_live.rb` checks the anthropic
adapter against the real API: a call, a stream, a tool runner and a failed
call, printing the rows and PASS or FAIL for each check. It sends nothing to
BigQuery and costs a few thousand tokens of a small model:

```sh
ANTHROPIC_API_KEY=... bundle exec ruby bench/anthropic_live.rb
```

`bench/run.rb` measures what agent_trail costs an app: time on the request,
memory while BigQuery is down, and the wait at exit. It also uses the fake
server and a fake table. Set `AGENT_TRAIL_BQ_PROJECT` and
`AGENT_TRAIL_BQ_DATASET` to also time the real insertAll (it writes 10,000
rows to that dataset). Update the README's Performance section when the
numbers change:

```sh
bundle exec ruby bench/run.rb
```

The BigQuery specs in `spec/integration` write to
[bigquery-emulator](https://github.com/goccy/bigquery-emulator) and are
skipped unless it is running. No Google Cloud account is needed:

```sh
bigquery-emulator --project=test-project --dataset=analytics --port=9050
BIGQUERY_EMULATOR_HOST=http://localhost:9050/ bundle exec rspec spec/integration
```

`spec/integration/bigquery_real_spec.rb` and
`spec/integration/readme_queries_spec.rb` run against real BigQuery, in a
test project you can throw away; `spec/support/real_bigquery.rb` says what
to set up. They use your Application Default Credentials and impersonate a
writer service account, so no key file is involved. The second runs the SQL
in the README's "Asking Questions" section as written: change it there and
in the spec together.

## Pull requests

- Keep each commit to one change, with its specs in the same commit.
- Write commit messages that say what changed and why.
- Run `bundle exec rake` before pushing.
- Add an entry under `Unreleased` in `CHANGELOG.md` for user-facing changes.
- Never commit credentials, service account keys or `.env` files, and keep
  real prompts and user data out of specs and fixtures.

Please report security issues privately as described in
[SECURITY.md](SECURITY.md), not in public issues.

## Branches and releases

agent_trail works on one branch, `main`.

- Every change is a short-lived branch merged into `main` through a pull
  request. There is no `develop` branch, and no long-lived feature branch:
  a large feature lands as a series of small pull requests, tracked by a
  milestone and a parent issue.
- `main` can be released at any time. Parts of a feature that is not done
  yet may be merged when nothing reaches them yet or they are off unless
  turned on, and they are not described in the README or CHANGELOG until
  they work.
- A release is a `v*` tag on `main`. Versions follow Semantic Versioning:
  new features raise the minor version, fixes alone the patch version.
  While the version is 0.x, a change that breaks compatibility also raises
  the minor version and is called out in the CHANGELOG.

To release, on `main`:

1. Set `AgentTrail::VERSION` in `lib/agent_trail/version.rb`, and turn
   `Unreleased` in `CHANGELOG.md` into the version and date, in a pull
   request.
2. After it is merged, tag that commit and push the tag:
   `git tag v0.1.0 && git push origin v0.1.0`.

The `release` workflow then checks that the tag names the version, runs the
specs and publishes the gem to RubyGems.org through trusted publishing; no
one holds a RubyGems API key for it.
