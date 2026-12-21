# frozen_string_literal: true

# Builds a local index of every existing agent, keyed by normalized name.
#
# Needed before converting subjects to agents: creating a duplicate agent for a name
# that already exists would be worse than leaving the subject alone.
#
# Enumerated directly rather than searched. The search index does hold agents
# (25,304 people, 4,135 corporate on staging) but will not match them by title --
# every positive control missed, including titles copied straight out of the index --
# so a search-based check silently reports "nothing exists" and would licence
# duplicates across the board.
#
# Batches are small and retried: agent records carry names, notes and relationships,
# and 250 at a time reliably times out.
#
#   bundle exec ruby build_agent_index.rb

require 'archivesspace/client'
require 'active_support/all'
require 'json'
require_relative '../../../helper_methods.rb'
require_relative 'aspace_connection'
require_relative 'subject_normalizer'

ENVIRONMENT = ASpaceConnection.environment # set LCSH_ENVIRONMENT=staging|production
BATCH_SIZE = 40
MAX_RETRIES = 3
OUTPUT_PATH = File.join(__dir__, 'authority_cache', 'existing_agents.json')

AGENT_TYPES = {
  'people' => 'agent_person',
  'corporate_entities' => 'agent_corporate_entity',
  'families' => 'agent_family'
}.freeze

@client = ASpaceConnection.connect(ENVIRONMENT)
puts "Process started: #{Time.now}"

def fetch_batch(endpoint, ids)
  attempts = 0
  begin
    @client.get(endpoint, { query: { id_set: ids } }).parsed
  rescue StandardError => e
    attempts += 1
    raise e if attempts > MAX_RETRIES

    warn "  retry #{attempts}/#{MAX_RETRIES} on #{endpoint} after #{e.class}"
    sleep(attempts * 2)
    retry
  end
end

index = Hash.new { |h, k| h[k] = [] }
AGENT_TYPES.each do |path, type|
  endpoint = "/agents/#{path}"
  ids = @client.get(endpoint, { query: { all_ids: true } }).parsed
  puts "#{endpoint}: #{ids.count} agents"

  ids.each_slice(BATCH_SIZE).with_index(1) do |slice, batch|
    records = fetch_batch(endpoint, slice)
    Array(records).each do |agent|
      next unless agent.is_a?(Hash) && agent['uri']

      # title is the display form; sort_name on each name form catches variants that
      # would otherwise look like a new agent.
      labels = [agent['title']] + Array(agent['names']).map { |n| n['sort_name'] }
      labels.compact.uniq.each do |label|
        index[SubjectNormalizer.match_key(label)] << { 'uri' => agent['uri'], 'type' => type,
                                                       'title' => agent['title'] }
      end
    end
    puts "  #{[batch * BATCH_SIZE, ids.count].min}/#{ids.count}" if (batch % 25).zero?
  end
end

index.each_value(&:uniq!)
File.write(OUTPUT_PATH, JSON.pretty_generate(index))
puts "Indexed #{index.count} distinct agent names -> #{OUTPUT_PATH}"
puts "Process ended: #{Time.now}"
