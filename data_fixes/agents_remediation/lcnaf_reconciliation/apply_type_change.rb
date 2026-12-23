# frozen_string_literal: true

require_relative 'agent_writes'

$stdout.sync = true
PLAN = File.join(__dir__, 'type_change_plan.csv')
SYSTEM_KEYS = %w[lock_version created_by last_modified_by create_time system_mtime user_mtime uri persistent_id ref].freeze
NAME_TYPES = { 'agent_person' => 'name_person', 'agent_corporate_entity' => 'name_corporate_entity',
               'agent_family' => 'name_family' }.freeze
opts = AgentWrites.options
client = AgentWrites.client
rows = AgentWrites.read_csv(PLAN).select { |r| r['action'] == 'recreate' }
rows = rows.select { |r| opts[:uris].include?(r['uri']) } if opts[:uris]
rows = rows.first(opts[:limit]) if opts[:limit]
AgentWrites.banner('apply_type_change', rows.size)

def clean(value)
  case value
  when Hash then value.except(*SYSTEM_KEYS).transform_values { |v| clean(v) }
  when Array then value.map { |v| clean(v) }
  else value
  end
end

def build_agent(old, row)
  type = row['to_type']
  name = JSON.parse(row['new_parts']).merge(
    'jsonmodel_type' => NAME_TYPES.fetch(type), 'authorized' => true, 'is_display_name' => true,
    'sort_name_auto_generate' => true, 'source' => row['source'].to_s.empty? ? 'local' : row['source']
  )
  shared = row['authority_id'].to_s == AgentForms.authorized_name(old)['authority_id'].to_s.strip
  name['authority_id'] = row['authority_id'] unless row['authority_id'].to_s.empty? || shared
  name['rules'] = row['rules'] unless row['rules'].to_s.empty?
  name['name_order'] = 'inverted' if type == 'agent_person'
  agent = { 'jsonmodel_type' => type, 'publish' => old['publish'], 'names' => [name],
            'dates_of_existence' => clean(Array(old['dates_of_existence'])), 'notes' => clean(Array(old['notes'])) }
  add_agent_maintenance_history(agent, "#{AgentWrites::RUN_NOTE}: recreated from #{old['uri']} " \
                                       "(was #{old['jsonmodel_type']}; LC record #{row['lc_uri']})")
  agent
end

def record_uris(client, uri)
  (1..20).each_with_object([]) do |page, out|
    r = client.get('/search', { query: { q: "agent_uris:\"#{uri}\"", page: page, page_size: 250, fields: %w[uri] } }).parsed
    out.concat(r['results'].map { |d| d['uri'] })
    break out if page >= r['last_page'].to_i
  end.uniq
end

def link_key(l) = [l['ref'], l['role'], l['relator'], Array(l['terms']).map { |t| [t['term'], t['term_type']] }]

def repoint(record, from, to)
  moved = 0
  kept = []
  record['linked_agents'].each do |link|
    link = link.merge('ref' => to) if link['ref'] == from && (moved += 1)
    kept << link.except('_resolved') unless kept.any? { |k| link_key(k) == link_key(link) }
  end
  record['linked_agents'] = kept
  moved
end

def set_identifiers(client, uri, row, old)
  agent = client.get(uri).parsed
  ids = [{ 'record_identifier' => AgentForms.record_identifier(agent), 'source' => 'local', 'primary_identifier' => true }]
  lccn = LcNames.lccn(row['authority_id'].to_s) unless row['authority_id'].to_s.match?(/viaf/i)
  ids << { 'record_identifier' => lccn, 'source' => 'lcnaf', 'primary_identifier' => false } if lccn
  viaf = Array(old['agent_record_identifiers']).find { |r| r['source'] == 'viaf' && !r['primary_identifier'] }
  ids << viaf.slice('record_identifier', 'source', 'primary_identifier') if viaf
  agent['agent_record_identifiers'] = ids.map { |r| r.merge('jsonmodel_type' => 'agent_record_identifier') }
  client.post(uri, agent)
end

def restore_authority_id(client, uri, row)
  return if row['authority_id'].to_s.empty?

  agent = client.get(uri).parsed
  name = AgentForms.authorized_name(agent)
  return if name['authority_id'].to_s == row['authority_id']

  name['authority_id'] = row['authority_id']
  client.post(uri, agent)
end

log = CSV.open(AgentWrites.log_path('apply_type_change'), 'w')
log << %w[old new heading record status]
counts = Hash.new(0)
note = lambda do |*fields|
  counts[fields.last.split(':').first] += 1
  log << fields
  log.flush
end
rows.each do |row|
  old = AgentWrites.fetch(client, row['uri'])
  if old.nil? || old['jsonmodel_type'] != row['from_type'] || AgentWrites.held.include?(row['uri'])
    note.call(row['uri'], nil, row['heading'], nil, 'SKIPPED: gone, already retyped, or on hold')
    next
  end
  records = record_uris(client, row['uri'])
  unless opts[:apply]
    note.call(row['uri'], nil, row['heading'], nil, "would recreate as #{row['to_type']} and re-point #{records.size} records")
    next
  end

  response = client.post(AgentForms.endpoint_for(row['to_type']), build_agent(old, row))
  body = response.parsed.is_a?(Hash) ? response.parsed : {}
  new_uri = body['uri']
  new_uri ||= Array(body['error'].is_a?(Hash) ? body['error']['conflicting_record'] : nil).first
  new_uri ||= Array(body['conflicting_record']).first
  unless new_uri
    note.call(row['uri'], nil, row['heading'], nil, "FAILED create: #{AgentWrites.error_text(response)}")
    next
  end
  created = response.status_code == 200
  set_identifiers(client, new_uri, row, old) if created
  failed = false
  records.each do |record_uri|
    record = AgentWrites.fetch(client, record_uri)
    next if record.nil? || repoint(record, row['uri'], new_uri).zero?

    r = client.post(record_uri, record)
    status = r.status_code == 200 ? 're-pointed' : "FAILED re-point: #{AgentWrites.error_text(r)}"
    failed ||= status.start_with?('FAILED')
    note.call(row['uri'], new_uri, row['heading'], record_uri, status)
  end
  still = records.any? { |r| Array(AgentWrites.fetch(client, r)&.dig('linked_agents')).any? { |l| l['ref'] == row['uri'] } }
  status =
    if failed || still then 'SKIPPED delete: old agent still linked'
    else
      d = client.delete(row['uri'])
      if d.status_code == 200
        restore_authority_id(client, new_uri, row) if created
        "old agent deleted (#{created ? 'new agent' : 'existing agent'})"
      else
        "FAILED delete: #{AgentWrites.error_text(d)}"
      end
    end
  note.call(row['uri'], new_uri, row['heading'], nil, status)
end
log.close
counts.each { |k, n| puts "#{n}\t#{k}" }
puts "Process ended: #{Time.now}"
