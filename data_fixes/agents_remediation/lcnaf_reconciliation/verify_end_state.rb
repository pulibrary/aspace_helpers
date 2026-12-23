# frozen_string_literal: true

require 'csv'
require 'json'
require_relative 'agent_forms'

EXPORT = ARGV[0] || File.join(__dir__, 'agents_full.jsonl')
CLASSIFIED = ARGV[1] || File.join(__dir__, 'agents_classified.csv')

rows = CSV.read(CLASSIFIED, headers: true, encoding: 'bom|utf-8').map(&:to_h)
after = File.foreach(EXPORT, encoding: 'utf-8').map { |l| JSON.parse(l) }.to_h { |a| [a['uri'], a] }
latest = {}
Dir[File.join(__dir__, 'apply_agent_updates_log_*.csv')].reject { |p| p.include?('DRYRUN') }.sort.each do |path|
  CSV.foreach(path, headers: true, encoding: 'bom|utf-8') { |r| latest[r['uri']] = r['status'] }
end
failed = latest.select { |_, status| status.start_with?('FAILED') }.keys

mismatch = Hash.new { |h, k| h[k] = [] }
rows.each do |r|
  agent = after[r['uri']] or next
  name = AgentForms.authorized_name(agent)
  mismatch['source'] << r['uri'] if !r['final_source'].to_s.empty? && name['source'].to_s != r['final_source']
  mismatch['authority_id'] << r['uri'] if name['authority_id'].to_s != r['final_authority_id'].to_s
  mismatch['rules'] << r['uri'] if r.key?('final_rules') && name['rules'].to_s != r['final_rules'].to_s
  flags = JSON.parse(r['final_flags'].to_s.empty? ? '{}' : r['final_flags'])
  mismatch['flags'] << r['uri'] if flags.any? { |flag, value| (name[flag] == true) != value }
  mismatch['name'] << r['uri'] if AgentForms.parts(name, agent['jsonmodel_type']) != JSON.parse(r['final_parts'])
  mismatch['entity_ids'] << r['uri'] if Array(agent['agent_identifiers']).map { |e| e.slice('entity_identifier', 'identifier_type') } != JSON.parse(r['entity_ids_proposed'])
  mismatch['record_ids'] << r['uri'] if Array(agent['agent_record_identifiers']).map { |e| e.slice('record_identifier', 'source', 'primary_identifier') } != JSON.parse(r['record_ids_proposed'])
end
puts "checked #{rows.count { |r| after[r['uri']] }} agents against #{File.basename(CLASSIFIED)}; refused updates: #{failed.size}"
%w[name source authority_id rules flags record_ids entity_ids].each do |field|
  unexplained = mismatch[field] - failed
  puts format('  %-13s %5d differ, %5d not explained by a refused update %s', field, mismatch[field].size, unexplained.size,
              unexplained.first(5).inspect)
end
