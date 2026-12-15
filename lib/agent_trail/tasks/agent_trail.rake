# frozen_string_literal: true

namespace :agent_trail do
  desc "Create the agent_events table in BigQuery, partitioned and clustered like the official plugin"
  task create_table: :environment do
    creator = AgentTrail::TableCreator.new
    case creator.create
    when :created then puts "Created #{creator.full_table_id}"
    when :exists then puts "#{creator.full_table_id} already exists; left unchanged"
    end
  end
end
