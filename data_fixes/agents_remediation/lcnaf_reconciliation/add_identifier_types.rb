# frozen_string_literal: true

require_relative 'agent_writes'

NEW_VALUES = %w[isni wikidata orcid].freeze

client = AgentWrites.client
enum = client.get('/config/enumerations').parsed.find { |e| e['name'] == 'identifier_type' }
abort 'identifier_type enumeration not found' unless enum

missing = NEW_VALUES - enum['values']
puts "identifier_type (#{enum['uri']}): #{enum['values'].join(', ')}"
if missing.empty?
  puts 'Nothing to add.'
  exit
end
puts "Would add: #{missing.join(', ')}"
exit unless AgentWrites.options[:apply]

enum['values'] += missing
response = client.post(enum['uri'], enum)
abort "Failed: #{AgentWrites.error_text(response)}" unless response.status_code == 200

puts "Added. Now: #{client.get(enum['uri']).parsed['values'].join(', ')}"
