# frozen_string_literal: true

require_relative 'agent_writes'

$stdout.sync = true
opts = AgentWrites.options
client = AgentWrites.client
classified = AgentWrites.read_csv(AgentWrites::CLASSIFIED).to_h { |r| [r['uri'], r] }
plan_path = ARGV.find { |a| a.start_with?('--plan=') }&.split('=', 2)&.last || AgentWrites::MERGE_PLAN
groups = AgentWrites.read_csv(plan_path).select { |r| r['mode'] == 'auto' }.group_by { |r| r['group'] }.values
groups = groups.select { |g| g.any? { |r| opts[:uris].include?(r['uri']) } } if opts[:uris]
groups = groups.first(opts[:limit]) if opts[:limit]
AgentWrites.banner('apply_agent_merges', groups.size)

def live_parts(agent)
  AgentForms.parts(AgentForms.authorized_name(agent), agent['jsonmodel_type'])
end

def linked_records(client, uri)
  (1..20).each_with_object([]) do |page, out|
    result = client.get('/search', { query: { q: "agent_uris:\"#{uri}\"", page: page, page_size: 250,
                                              fields: %w[uri] } }).parsed
    out.concat(result['results'].map { |d| d['uri'] })
    break out if page >= result['last_page'].to_i
  end
end

def link_content(link)
  [link['relator'], link['title'], Array(link['terms']).map { |t| [t['term'], t['term_type']] }]
end

def collapsing_record(client, uris)
  shared = uris.flat_map { |u| linked_records(client, u).uniq }.tally.select { |_, n| n > 1 }.keys
  shared.find do |record_uri|
    links = Array(AgentWrites.fetch(client, record_uri)&.dig('linked_agents')).select { |l| uris.include?(l['ref']) }
    links.group_by { |l| l['role'] }.any? do |_, same_role|
      same_role.map { |l| l['ref'] }.uniq.size > 1 && same_role.map { |l| link_content(l) }.uniq.size > 1
    end
  end
end

def problem(client, group, classified)
  uris = group.map { |r| r['uri'] }
  return 'on hold list' if uris.any? { |u| AgentWrites.held.include?(u) }

  uris.each do |uri|
    agent = AgentWrites.fetch(client, uri)
    return "#{uri} no longer exists" unless agent
    return "#{uri} changed since the export" if live_parts(agent) != JSON.parse(classified.dig(uri, 'current_parts') || '{}')
  end
  return nil if (uris & AgentWrites.options[:allow_collapse]).any?

  record = collapsing_record(client, uris)
  record ? "#{record} links several members with the same role but different relator, title or terms" : nil
end

log = CSV.open(AgentWrites.log_path('apply_agent_merges'), 'w')
log << %w[survivor victims headings status]
counts = Hash.new(0)
groups.each_with_index do |group, i|
  survivor = group.find { |r| r['action'] == 'keep' }['uri']
  victims = group.reject { |r| r['action'] == 'keep' }.map { |r| r['uri'] }
  headings = group.map { |r| r['current_heading'] }.join(' | ')
  status =
    if (issue = problem(client, group, classified))
      "SKIPPED: #{issue}"
    elsif !opts[:apply]
      'would merge'
    else
      response = client.post('/merge_requests/agent', { merge_destination: { ref: survivor },
                                                         merge_candidates: victims.map { |v| { ref: v } } })
      if response.status_code != 200
        "FAILED: #{AgentWrites.error_text(response)}"
      elsif victims.any? { |v| AgentWrites.fetch(client, v) }
        'FAILED: merge reported success but a candidate still exists'
      else
        'merged'
      end
    end
  counts[status.split(':').first] += 1
  # bearer:disable ruby_lang_file_generation
  log << [survivor, victims.join(' '), headings, status]
  log.flush
  puts "  #{i + 1}/#{groups.size}" if ((i + 1) % 50).zero?
end
log.close
counts.each { |k, n| puts "#{n}\t#{k}" }
puts "Process ended: #{Time.now}"
