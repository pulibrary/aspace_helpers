# frozen_string_literal: true

require_relative 'agent_writes'

$stdout.sync = true
opts = AgentWrites.options
client = AgentWrites.client
list = ARGV.find { |a| a.start_with?('--list=') }&.split('=', 2)&.last
rows = if list
         File.readlines(list).map(&:strip).reject(&:empty?).map { |u| { 'uri' => u, 'title' => nil } }
       else
         AgentWrites.read_csv(AgentWrites::CLASSIFIED).select { |r| r['unlinked'] == 'true' }
       end
rows = rows.first(opts[:limit]) if opts[:limit]
AgentWrites.banner('delete_unlinked_agents', rows.size)
repository_agents = client.get('/repositories').parsed.filter_map { |r| r.dig('agent_representation', 'ref') }.to_set

def still_unlinked?(client, agent)
  Array(agent['linked_agent_roles']).empty? && Array(agent['related_agents']).empty? &&
    AgentWrites.linked_count(client, agent['uri']).zero?
end

log = CSV.open(AgentWrites.log_path('delete_unlinked_agents'), 'w')
log << %w[uri heading status]
counts = Hash.new(0)
rows.each do |row|
  agent = AgentWrites.fetch(client, row['uri'])
  status =
    if AgentWrites.held.include?(row['uri']) then 'SKIPPED: on hold list'
    elsif agent.nil? then 'SKIPPED: no longer exists'
    elsif repository_agents.include?(row['uri']) then 'SKIPPED: represents a repository'
    elsif !still_unlinked?(client, agent) then 'SKIPPED: now linked'
    elsif !opts[:apply] then 'would delete'
    else
      response = client.delete(row['uri'])
      response.status_code == 200 ? 'deleted' : "FAILED: #{AgentWrites.error_text(response)}"
    end
  counts[status.split(':').first] += 1
  log << [row['uri'], row['title'] || agent&.dig('title'), status]
  log.flush
end
log.close
counts.each { |k, n| puts "#{n}\t#{k}" }
puts "Process ended: #{Time.now}"
