# frozen_string_literal: true

require_relative 'agent_writes'

$stdout.sync = true
EXPORT = ARGV[0] || File.join(__dir__, 'agents_full.jsonl')
OUTPUT = File.join(__dir__, 'subject_style_plan.csv')
SUBJECTS = File.join(__dir__, '../../subject_remediation/lcsh_reconciliation')
DECISIONS = File.join(SUBJECTS, 'segment_decisions.csv')
DICTIONARY = Dir[File.join(SUBJECTS, 'run_*', 'segment_dictionary.csv')].max_by { |p| File.mtime(p) }
PRINCETON = '/agents/corporate_entities/1942'
DELIMITER = /\s*(?:--+|[—–])\s*/

def key(text) = AgentForms.word_key(text.to_s.unicode_normalize(:nfkd).gsub(/\p{Mn}/, '').gsub(AgentForms::YEAR, ''))

def term_key(text) = AgentForms.word_key(text.to_s.unicode_normalize(:nfkd).gsub(/\p{Mn}/, ''))

def term_types
  types = {}
  CSV.foreach(DICTIONARY, headers: true, encoding: 'bom|utf-8') do |r|
    next if r['term_type'].to_s.empty?

    types[term_key(r['segment'])] ||= { 'type' => r['term_type'], 'label' => r['authorized_label'].to_s.empty? ? nil : r['authorized_label'] }
  end
  CSV.foreach(DECISIONS, headers: true, encoding: 'bom|utf-8') do |r|
    types[term_key(r['segment'])] = (types[term_key(r['segment'])] || {}).merge('type' => r['term_type'])
  end
  types
end

def split_heading(agent)
  name = AgentForms.authorized_name(agent)
  parts = AgentForms.parts(name, agent['jsonmodel_type'])
  text = parts.slice(*AgentForms::NAME_TEXT_PARTS).values.join('. ')
  if text.match?(DELIMITER)
    main, *subdivisions = text.split(DELIMITER).map { |s| AgentForms.tidy(s) }
  else
    segments = text.split(/\.\s+/).map { |s| AgentForms.tidy(s) }
    main = segments[0..-2].join('. ')
    subdivisions = [segments.last]
  end
  [main, subdivisions.reject(&:empty?)]
end

agents = File.foreach(EXPORT, encoding: 'utf-8').map { |l| JSON.parse(l) }
by_key = Hash.new { |h, k| h[k] = [] }
agents.each do |a|
  [a['title'], AgentForms.heading(AgentForms.parts(AgentForms.authorized_name(a), a['jsonmodel_type']), a['jsonmodel_type'])]
    .uniq.each { |label| by_key[key(label)] << a }
end
by_key.each_value(&:uniq!)
types = term_types
candidates = agents.select do |a|
  issues = AgentForms.structural_issues(a)
  issues.include?('subject_subdivision_in_name') || issues.include?('princeton_subject_like')
end

client = AgentWrites.client
princeton = client.get(PRINCETON).parsed
abort "#{PRINCETON} is not Princeton University: #{princeton['title'].inspect}" unless princeton['title'] == 'Princeton University'

def links_of(client, uri)
  records = (1..20).each_with_object([]) do |page, out|
    result = client.get('/search', { query: { q: "agent_uris:\"#{uri}\"", page: page, page_size: 250, fields: %w[uri] } }).parsed
    out.concat(result['results'].map { |d| d['uri'] })
    break out if page >= result['last_page'].to_i
  end
  records.uniq.flat_map do |record_uri|
    record = AgentWrites.fetch(client, record_uri) || {}
    Array(record['linked_agents']).select { |l| l['ref'] == uri }.map do |l|
      { 'record' => record_uri, 'title' => record['title'] || record['display_string'], 'role' => l['role'],
        'relator' => l['relator'], 'terms' => Array(l['terms']).map { |t| t.slice('term', 'term_type') } }
    end
  end
end

rows = candidates.map do |agent|
  main, subdivisions = split_heading(agent)
  targets = main.start_with?('Princeton University') && key(main) == key('Princeton University') ? [princeton] : by_key[key(main)].reject { |a| a['uri'] == agent['uri'] }
  terms = subdivisions.map do |s|
    known = types[term_key(s)]
    { 'term' => known&.dig('label') || s, 'term_type' => known&.dig('type') || 'topical' }
  end
  unconfirmed = subdivisions.reject { |s| types.key?(term_key(s)) }
  links = links_of(client, agent['uri'])
  reasons = []
  reasons << "no agent named \"#{main}\"" if targets.empty?
  reasons << "several agents named \"#{main}\": #{targets.map { |t| t['uri'] }.join(' ')}" if targets.size > 1
  reasons << 'no subdivision to carry' if subdivisions.empty?
  reasons << "not an established subdivision: #{unconfirmed.join(', ')}" if unconfirmed.any?
  other_roles = links.reject { |l| l['role'] == 'subject' }
  reasons << "linked as #{other_roles.map { |l| l['role'] }.uniq.join('/')}, where terms do not apply" if other_roles.any?
  target = targets.size == 1 ? targets.first : nil
  { 'uri' => agent['uri'], 'heading' => agent['title'], 'target' => target&.dig('uri'), 'target_title' => target&.dig('title'),
    'terms' => terms.to_json, 'unconfirmed_term_types' => unconfirmed.join('; '),
    'links' => links.size, 'link_detail' => links.map { |l| "#{l['record']} (#{l['role']})" }.join(' | '),
    'links_json' => links.to_json, 'action' => reasons.empty? ? 'convert' : 'review', 'reasons' => reasons.join('; ') }
end

CSV.open(OUTPUT, 'w', write_headers: true, headers: rows.first.keys) { |csv| rows.each { |r| csv << r.values } }
puts "#{rows.size} subject-style agents: #{rows.map { |r| r['action'] }.tally}"
rows.each do |r|
  line = "  #{r['action'].ljust(7)} #{r['uri']} #{r['heading'].inspect} -> #{r['target_title'] || '?'} -- " \
         "#{JSON.parse(r['terms']).map { |t| "#{t['term']} (#{t['term_type']})" }.join(' -- ')} [#{r['links']} links]"
  line += " | #{r['reasons']}" unless r['reasons'].empty?
  puts line
end
puts "-> #{OUTPUT}"
