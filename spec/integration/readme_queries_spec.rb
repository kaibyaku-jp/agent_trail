# frozen_string_literal: true

require "securerandom"
require_relative "../support/real_bigquery"

# The SQL in the README's "Asking Questions" section, run as written against
# rows agent_trail wrote to real BigQuery, so the README cannot show a query
# that fails or answers wrongly. Only the table name is replaced, and each
# query is narrowed to this run's rows by one extra condition.
RSpec.describe "the README's queries" do
  readme = File.read(File.expand_path("../../README.md", __dir__))
  section = readme[/^## Asking Questions\n(.*?)(?=^## )/m, 1]
  queries = section.to_s.scan(/^```sql\n(.*?)^```/m).flatten
  table_in_readme = "`my-gcp-project.agent_analytics.agent_events`"

  it "are the three this spec checks, each reading the README's table" do
    expect(queries.size).to eq(3)
    expect(queries).to all(include(table_in_readme).and(include("WHERE ")))
  end

  describe "against real BigQuery", :bigquery do
    include_context "real BigQuery"

    let(:readme_table) { table_in_readme }
    let(:marker) { "readme-#{SecureRandom.hex(4)}" }
    let(:tokens) { Struct.new(:input, :output) }

    def chat(model, input, output)
      ActiveSupport::Notifications.instrument("chat.ruby_llm", model: model, input_messages: []) do |event|
        event[:tokens] = tokens.new(input, output)
      end
    end

    def failed_chat
      ActiveSupport::Notifications.instrument("chat.ruby_llm", model: "model-a", input_messages: []) { raise "overloaded" }
    rescue RuntimeError
    end

    def tool(name, fail: false)
      ActiveSupport::Notifications.instrument("tool_call.ruby_llm", tool_name: name, tool_arguments: {}) do |event|
        raise "timeout" if fail
        event[:result] = "ok"
      end
    rescue RuntimeError
    end

    def run(query)
      sql = query.sub(readme_table, "`#{project}.#{dataset_id}.#{table_id}`")
        .sub("WHERE ", "WHERE STARTS_WITH(user_id, @marker) AND ")
      owner.query(sql, params: {marker: marker}).map(&:to_h)
    end

    before do
      record do
        AgentTrail.with_context(user_id: "#{marker}-u", prompt_version: "#{marker}-new") do
          chat("model-a", 100, 20)
          chat("model-a", 50, 10)
          failed_chat
        end
        AgentTrail.with_context(user_id: "#{marker}-u", prompt_version: "#{marker}-old") do
          chat("model-a", 300, 40)
        end
        AgentTrail.with_context(user_id: "#{marker}-v", prompt_version: "#{marker}-old") do
          chat("model-b", 10, 5)
          3.times { tool("#{marker}-search") }
          tool("#{marker}-search", fail: true)
          tool("#{marker}-lookup")
        end
      end
    end

    it "count tokens by user and model, most output first" do
      expect(run(queries[0])).to eq([
        {user_id: "#{marker}-u", model: "model-a", responses: 3, input_tokens: 450, output_tokens: 70},
        {user_id: "#{marker}-v", model: "model-b", responses: 1, input_tokens: 10, output_tokens: 5}
      ])
    end

    it "compare prompt versions by responses, errors, tokens and latency" do
      rows = run(queries[1])

      expect(rows.map { |r| r.except(:p95_ms) }).to eq([
        {prompt_version: "#{marker}-new", responses: 2, errors: 1, avg_tokens: 90.0},
        {prompt_version: "#{marker}-old", responses: 2, errors: 0, avg_tokens: 177.5}
      ])
      expect(rows.map { |r| r[:p95_ms] }).to all(be_an(Integer))
    end

    it "rank tools by errors, with error rate and latency" do
      rows = run(queries[2])

      expect(rows.map { |r| r.except(:avg_ms) }).to eq([
        {tool: "#{marker}-search", calls: 4, errors: 1, error_rate: 0.25},
        {tool: "#{marker}-lookup", calls: 1, errors: 0, error_rate: 0.0}
      ])
      expect(rows.map { |r| r[:avg_ms] }).to all(be_a(Float))
    end
  end
end
