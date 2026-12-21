# frozen_string_literal: true

require_relative 'agent_writes'
require_relative 'subject_style'

$stdout.sync = true
PLAN = File.join(__dir__, 'subject_style_plan.csv')
opts = AgentWrites.options
DELETE = ARGV.include?('--delete')
client = AgentWrites.client
rows = AgentWrites.read_csv(PLAN).select { |r| r['action'] == 'convert' }
rows = rows.select { |r| opts[:uris].include?(r['uri']) } if opts[:uris]
rows = rows.first(opts[:limit]) if opts[:limit]
AgentWrites.banner("apply_subject_style#{' (with --delete)' if DELETE}", rows.size)

def record_uris(client, uri)
  (1..20).each_with_object([]) do |page, out|
    result = client.get('/search', { query: { q: "agent_uris:\"#{uri}\"", page: page, page_size: 250, fields: %w[uri] } }).parsed
    out.concat(result['results'].map { |d| d['uri'] })
    break out if page >= result['last_page'].to_i
  end.uniq
end

log = CSV.open(AgentWrites.log_path('apply_subject_style'), 'w')
log << %w[agent heading target record status]
counts = Hash.new(0)
rows.each do |row|
  source = row['uri']
  target = row['target']
  terms = JSON.parse(row['terms'])
  agent = AgentWrites.fetch(client, source)
  if agent.nil?
    log << [source, row['heading'], target, nil, 'SKIPPED: agent no longer exists']
    counts['SKIPPED'] += 1
    next
  end
  if AgentWrites.held.include?(source) || agent['title'] != row['heading']
    log << [source, row['heading'], target, nil, 'SKIPPED: on hold list or renamed since the plan']
    counts['SKIPPED'] += 1
    next
  end

  record_uris(client, source).each do |record_uri|
    record = AgentWrites.fetch(client, record_uri)
    others = Array(record&.dig('linked_agents')).select { |l| l['ref'] == source && l['role'] != 'subject' }
    status =
      if record.nil? then 'SKIPPED: record no longer exists'
      elsif others.any? then "SKIPPED: linked as #{others.map { |l| l['role'] }.uniq.join('/')}"
      elsif SubjectStyle.move_links(record, source, target, terms).zero? then 'no subject link to move'
      elsif !opts[:apply] then 'would re-point'
      else
        response = client.post(record_uri, record)
        response.status_code == 200 ? 're-pointed' : "FAILED: #{AgentWrites.error_text(response)}"
      end
    counts[status.split(':').first] += 1
    # bearer:disable ruby_lang_file_generation
    log << [source, row['heading'], target, record_uri, status]
  end

  next unless DELETE

  still = record_uris(client, source).select do |record_uri|
    Array(AgentWrites.fetch(client, record_uri)&.dig('linked_agents')).any? { |l| l['ref'] == source }
  end
  live = AgentWrites.fetch(client, source)
  status =
    if still.any? || Array(live&.dig('linked_agent_roles')).any? then "SKIPPED delete: still linked from #{still.join(' ')}"
    elsif !opts[:apply] then 'would delete agent'
    else
      response = client.delete(source)
      response.status_code == 200 ? 'agent deleted' : "FAILED delete: #{AgentWrites.error_text(response)}"
    end
  counts[status.split(':').first] += 1
  log << [source, row['heading'], target, nil, status]
ensure
  log.flush
end
log.close
counts.each { |k, n| puts "#{n}\t#{k}" }
puts "Process ended: #{Time.now}"
