# frozen_string_literal: true

require_relative 'agent_writes'

$stdout.sync = true
opts = AgentWrites.options
LIST = ARGV.find { |a| a.start_with?('--list=') }&.split('=', 2)&.last
ALLOWED = ARGV.find { |a| a.start_with?('--resources=') }&.split('=', 2)&.last.to_s.split(',').to_set
abort 'usage: delete_collection_agents.rb --list=agents.txt --resources=/repositories/6/resources/1720,... [--apply]' if LIST.nil? || ALLOWED.empty?

client = AgentWrites.client
agents = File.readlines(LIST).map(&:strip).reject(&:empty?)
agents = agents.first(opts[:limit]) if opts[:limit]
AgentWrites.banner('delete_collection_agents', agents.size)

def record_uris(client, uri)
  (1..20).each_with_object([]) do |page, out|
    r = client.get('/search', { query: { q: "agent_uris:\"#{uri}\"", page: page, page_size: 250, fields: %w[uri] } }).parsed
    out.concat(r['results'].map { |d| d['uri'] })
    break out if page >= r['last_page'].to_i
  end.uniq
end

def in_allowed?(record, uri)
  ALLOWED.include?(record.dig('resource', 'ref')) || ALLOWED.include?(uri)
end

log = CSV.open(AgentWrites.log_path('delete_collection_agents'), 'w')
log << %w[agent title record role status]
counts = Hash.new(0)
agents.each do |uri|
  agent = AgentWrites.fetch(client, uri)
  if agent.nil?
    log << [uri, nil, nil, nil, 'SKIPPED: no longer exists']
    counts['SKIPPED'] += 1
    next
  end
  if AgentWrites.held.include?(uri)
    log << [uri, agent['title'], nil, nil, 'SKIPPED: on hold list']
    counts['SKIPPED'] += 1
    next
  end
  records = record_uris(client, uri).map { |r| [r, AgentWrites.fetch(client, r)] }
  outside = records.reject { |r, rec| rec && in_allowed?(rec, r) }
  if outside.any?
    log << [uri, agent['title'], outside.map(&:first).join(' '), nil, 'SKIPPED: linked outside the allowed collections']
    counts['SKIPPED'] += 1
    next
  end

  failed = false
  records.each do |record_uri, record|
    roles = record['linked_agents'].select { |l| l['ref'] == uri }.map { |l| l['role'] }
    next if roles.empty?

    record['linked_agents'] = record['linked_agents'].reject { |l| l['ref'] == uri }
    status =
      if opts[:apply]
        response = client.post(record_uri, record)
        response.status_code == 200 ? 'unlinked' : "FAILED unlink: #{AgentWrites.error_text(response)}"
      else
        'would unlink'
      end
    failed ||= status.start_with?('FAILED')
    counts[status.split(':').first] += 1
    # bearer:disable ruby_lang_file_generation
    log << [uri, agent['title'], record_uri, roles.join(';'), status]
  end

  status =
    if failed then 'SKIPPED delete: an unlink failed'
    elsif !opts[:apply] then 'would delete agent'
    elsif records.any? { |r, _| Array(AgentWrites.fetch(client, r)&.dig('linked_agents')).any? { |l| l['ref'] == uri } }
      'SKIPPED delete: still linked'
    else
      response = client.delete(uri)
      response.status_code == 200 ? 'agent deleted' : "FAILED delete: #{AgentWrites.error_text(response)}"
    end
  counts[status.split(':').first] += 1
  log << [uri, agent['title'], nil, nil, status]
  log.flush
end
log.close
counts.each { |k, n| puts "#{n}\t#{k}" }
puts "Process ended: #{Time.now}"
