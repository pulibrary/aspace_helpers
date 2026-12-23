# frozen_string_literal: true

require 'csv'
require 'json'
require_relative 'agent_update'

EXPORT = ARGV[0] || File.join(__dir__, 'agents_full.jsonl')
CLASSIFIED = File.join(__dir__, 'agents_classified.csv')
OUTPUT = File.join(__dir__, 'pending_uris.txt')

rows = CSV.read(CLASSIFIED, headers: true, encoding: 'bom|utf-8').to_h { |r| [r['uri'], r.to_h] }
pending = []
kinds = Hash.new(0)
File.foreach(EXPORT, encoding: 'utf-8') do |line|
  agent = JSON.parse(line)
  row = rows[agent['uri']] or next
  record, changes = AgentUpdate.build(agent, row)
  next unless record

  pending << [agent['uri'], agent['title'], changes.join(';')]
  kinds[changes.join(';')] += 1
end
File.write(OUTPUT, pending.map(&:first).join(','))
puts "#{pending.size} agents with automatic changes pending -> #{OUTPUT}"
kinds.sort_by { |_, n| -n }.each { |k, n| puts "  #{n}\t#{k}" }
pending.first(20).each { |p| puts "  #{p.inspect}" } if pending.size <= 20
