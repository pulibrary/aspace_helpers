# frozen_string_literal: true

require 'archivesspace/client'
require 'active_support/all'
require 'csv'
require 'fileutils'
require 'json'
require_relative '../../../helper_methods'
require_relative '../../subject_remediation/lcsh_reconciliation/aspace_connection'
require_relative 'agent_forms'

ENVIRONMENT = ASpaceConnection.environment
TYPES = %w[agent_person agent_corporate_entity agent_family].freeze
PAGE_SIZE = 250
OUT_DIR = __dir__
JSONL = File.join(OUT_DIR, 'agents_full.jsonl')
CSV_PATH = File.join(OUT_DIR, 'agents_full.csv')

@client = ASpaceConnection.connect(ENVIRONMENT)
puts "Process started: #{Time.now}"

def search_page(type, page)
  attempts = 0
  begin
    @client.get('/search', { query: { q: '*', type: [type], page: page, page_size: PAGE_SIZE } }).parsed
  rescue StandardError => e
    attempts += 1
    raise e if attempts > 4

    sleep(attempts * 3)
    retry
  end
end

agents = []
user_agents = Set.new
(1..).each do |page|
  result = @client.get('/users', { query: { page: page, page_size: 100 } }).parsed
  result['results'].each { |u| user_agents << u.dig('agent_record', 'ref') }
  break if page >= result['last_page'].to_i
end
users = 0
TYPES.each do |type|
  page = 1
  total = nil
  loop do
    result = search_page(type, page)
    total ||= result['total_hits']
    result['results'].each do |doc|
      if doc['is_user'] || user_agents.include?(doc['uri'])
        users += 1
        next
      end
      agents << JSON.parse(doc['json'])
    end
    break if page >= result['last_page'].to_i

    page += 1
  end
  puts "#{type}: #{total} in the index"
end

agents.uniq! { |a| a['uri'] }
endpoints = { 'agent_person' => 'people', 'agent_corporate_entity' => 'corporate_entities', 'agent_family' => 'families' }
endpoints.each do |type, path|
  have = agents.select { |a| a['jsonmodel_type'] == type }.to_set { |a| a['uri'].split('/').last.to_i }
  missing = @client.get("/agents/#{path}", { query: { all_ids: true } }).parsed - have.to_a
  next if missing.empty?

  extra = missing.each_slice(40).flat_map { |ids| @client.get("/agents/#{path}", { query: { id_set: ids } }).parsed }
  extra.reject! { |a| user_agents.include?(a['uri']) }
  puts "#{type}: #{missing.size} not returned by search paging, fetched directly (#{extra.size} kept)"
  agents.concat(extra)
end

File.open(JSONL, 'w') { |f| agents.each { |a| f.puts(a.to_json) } }
stamp = Time.now.strftime('%Y%m%d_%H%M')
FileUtils.cp(JSONL, File.join(OUT_DIR, "agents_full_#{ENVIRONMENT}_#{stamp}.jsonl"))

CSV.open(CSV_PATH, 'w', write_headers: true,
                        headers: %w[uri type title source rules authority_id primary_name rest_of_name
                                    subordinate_name_1 family_name dates record_ids entity_ids roles create_time]) do |csv|
  agents.each do |agent|
    name = AgentForms.authorized_name(agent)
    # bearer:disable ruby_lang_file_generation
    csv << [agent['uri'], agent['jsonmodel_type'], agent['title'], name['source'], name['rules'], name['authority_id'],
            name['primary_name'], name['rest_of_name'], name['subordinate_name_1'], name['family_name'], name['dates'],
            Array(agent['agent_record_identifiers']).map { |r| "#{r['source']}:#{r['record_identifier']}" }.join(' | '),
            Array(agent['agent_identifiers']).map { |r| r['entity_identifier'] }.join(' | '),
            Array(agent['linked_agent_roles']).join(';'), agent['create_time']]
  end
end

puts "Exported #{agents.size} agents (#{user_agents.size} staff-user agents skipped) -> #{JSONL}"
puts "Snapshot: agents_full_#{ENVIRONMENT}_#{stamp}.jsonl"
puts "Process ended: #{Time.now}"
