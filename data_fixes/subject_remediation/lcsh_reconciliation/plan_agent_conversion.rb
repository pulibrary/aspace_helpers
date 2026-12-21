# frozen_string_literal: true

# Plans the conversion of should_be_agent subjects into real agent records.
#
# Read-only. Produces agent_conversion_plan.csv, which apply_agent_conversion.rb
# consumes. Nothing is created, re-pointed or deleted here.
#
# For each subject it works out:
#   * the agent type, from the LCNAF MARC tag (100 person, 110/111 corporate)
#   * whether an agent for that name ALREADY exists -- roughly a third do, so this is
#     often a link-to-existing rather than a create
#   * the componentised name, from the record's MARC key (see agent_builder.rb)
#   * the subdivisions to carry onto the link, e.g. "Princeton University--Faculty"
#     keeps "Faculty" as a term on the linked_agents entry, as
#     ../agents_remediation/subjects2existing_agent.rb does
#   * every record that links to the subject, across all repositories
#
#   bundle exec ruby plan_agent_conversion.rb

require 'archivesspace/client'
require 'active_support/all'
require 'json'
require 'csv'
require 'net/http'
require_relative '../../../helper_methods.rb'
require_relative 'agent_builder'
require_relative 'aspace_connection'
require_relative 'subject_normalizer'

ENVIRONMENT = ASpaceConnection.environment # set LCSH_ENVIRONMENT=staging|production
CACHE_DIR = File.join(__dir__, 'authority_cache')
REPORT_PATH = File.join(__dir__, 'headings_tier3_report.csv')
AGENTS_PATH = File.join(CACHE_DIR, 'existing_agents.json')
LCNAF_PATH = File.join(CACHE_DIR, 'lcnaf_cache.json')
MARC_KEY_PATH = File.join(CACHE_DIR, 'agent_marc_keys.json')
PLAN_PATH = File.join(__dir__, 'agent_conversion_plan.csv')

@client = ASpaceConnection.connect(ENVIRONMENT)
puts "Process started: #{Time.now}"

lcnaf = JSON.parse(File.read(LCNAF_PATH, encoding: 'utf-8'))
existing = JSON.parse(File.read(AGENTS_PATH, encoding: 'utf-8'))
marc_keys = File.exist?(MARC_KEY_PATH) ? JSON.parse(File.read(MARC_KEY_PATH, encoding: 'utf-8')) : {}
puts "#{existing.count} existing agent names, #{marc_keys.count} cached MARC keys"

rows = CSV.parse(File.read(REPORT_PATH, encoding: 'bom|utf-8'), headers: true)
          .select { |row| row['category'] == 'should_be_agent' }
puts "#{rows.count} subjects flagged should_be_agent"

# The full MARC key, for componentising the name. The LCNAF cache holds only the tag.
def fetch_marc_key(uri)
  target = URI.parse("#{uri.sub('http://', 'https://')}.madsrdf.json")
  body = Net::HTTP.start(target.host, target.port, use_ssl: true, open_timeout: 15,
                                                   read_timeout: 25) { |http| http.get(target.request_uri) }.body
  # Net::HTTP hands back ASCII-8BIT; leaving it binary poisons the CSV writer as soon
  # as a name carries an accent.
  body.to_s.force_encoding(Encoding::UTF_8).scan(/"(1[0-9]{2}.{2}\$[^"]*)"/).flatten.first
rescue StandardError => e
  warn "  MARC key fetch failed for #{uri}: #{e.class}"
  nil
end

# Every record linked to this subject, across all repositories. `subject_uris` is the
# indexed field -- searching `subjects:` or using filter_term silently returns nothing
# useful.
def linked_records(subject_uri)
  found = []
  page = 1
  loop do
    result = @client.get('/search', { query: { q: "subject_uris:\"#{subject_uri}\"",
                                               page: page, page_size: 100 } }).parsed
    docs = result['results'] || []
    found.concat(docs.map { |doc| doc['id'] })
    break if found.length >= result['total_hits'].to_i || docs.empty?

    page += 1
  end
  found.uniq
rescue StandardError => e
  warn "  link search failed for #{subject_uri}: #{e.class}: #{e.message}"
  []
end

CSV.open(PLAN_PATH, 'w',
         write_headers: true,
         headers: %w[subject_uri heading name agent_type action existing_agent_uri
                     authority_id marc_key linked_count linked_records
                     subdivisions_json agent_json notes]) do |csv|
  rows.each_with_index do |row, i|
    terms = JSON.parse(row['proposed_terms_json'].to_s)
    name = terms.first&.dig('term').to_s
    subdivisions = terms[1..].to_a
    key = SubjectNormalizer.match_key(name)
    authority = lcnaf[key]

    unless authority.is_a?(Hash) && authority['marc_tag']
      csv << [row['uri'], row['current_terms'], name, nil, 'SKIP', nil, nil, nil, 0, nil,
              subdivisions.to_json, nil, 'no LCNAF record cached']
      next
    end

    agent_type = AgentBuilder.agent_type(authority['marc_tag'])
    if agent_type.nil?
      csv << [row['uri'], row['current_terms'], name, nil, 'SKIP', nil, authority['uri'], nil, 0, nil,
              subdivisions.to_json, nil, "tag #{authority['marc_tag']} is not an agent"]
      next
    end

    marc_key = marc_keys[key] ||= fetch_marc_key(authority['uri'])
    links = linked_records(row['uri'])
    match = (existing[key] || []).find { |a| a['type'] == agent_type } || (existing[key] || []).first

    if match
      csv << [row['uri'], row['current_terms'], name, agent_type, 'LINK_EXISTING', match['uri'],
              authority['uri'], marc_key, links.count, links.join(' '), subdivisions.to_json, nil,
              "existing #{match['type']}"]
    else
      agent = if marc_key
                AgentBuilder.build(heading: name, marc_key: marc_key,
                                   authority_id: authority['uri'], agent_type: agent_type)
              end
      csv << [row['uri'], row['current_terms'], name, agent_type, agent ? 'CREATE' : 'SKIP', nil,
              authority['uri'], marc_key, links.count, links.join(' '), subdivisions.to_json,
              agent&.to_json, agent ? nil : 'no MARC key; cannot componentise']
    end

    puts "  #{i + 1}/#{rows.count} #{row['uri']} #{name[0, 40]}" if ((i + 1) % 20).zero?
  end
end

File.write(MARC_KEY_PATH, JSON.pretty_generate(marc_keys))

plan = CSV.parse(File.read(PLAN_PATH, encoding: 'bom|utf-8'), headers: true)
puts
puts '=== PLAN ==='
plan.group_by { |r| r['action'] }.sort_by { |_, v| -v.length }.each do |action, list|
  puts "  #{action.to_s.ljust(14)} #{list.count}"
end
puts "  agents to create:   #{plan.count { |r| r['action'] == 'CREATE' }}"
puts "  links to re-point:  #{plan.sum { |r| r['linked_count'].to_i }}"
with_subdivisions = plan.count do |row|
  JSON.parse(row['subdivisions_json'].to_s).any?
rescue JSON::ParserError
  false
end
puts "  with subdivisions:  #{with_subdivisions}"
puts
puts "Wrote #{PLAN_PATH}"
puts "Process ended: #{Time.now}"
