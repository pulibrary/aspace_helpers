# frozen_string_literal: true

require_relative 'agent_writes'

$stdout.sync = true
PLAN = File.join(__dir__, 'agent_merge_plan.csv')
EXPORT = File.join(__dir__, 'agents_full.jsonl')
STAMP = Time.now.strftime('%Y%m%d_%H%M')
OUTPUT = File.join(__dir__, "pair_evidence_#{STAMP}.jsonl")
BATCH = File.join(__dir__, 'context_review', "pairs_#{STAMP}.txt")
NOTE_TYPES = %w[bioghist scopecontent abstract].freeze

client = AgentWrites.client
agents = File.foreach(EXPORT, encoding: 'utf-8').map { |l| JSON.parse(l) }.to_h { |a| [a['uri'], a] }
groups = AgentWrites.read_csv(PLAN).select { |r| r['mode'] == 'review' }.group_by { |r| r['group'] }.values
pairs = groups.select do |g|
  g.size == 2 && g.all? { |r| agents[r['uri']] } && g.count { |r| r['final_authority_id'].to_s.include?('id.loc.gov') } == 1
end
puts "#{groups.size} review groups; #{pairs.size} pairs where exactly one agent has an LC id"

def notes(record)
  Array(record['notes']).select { |n| NOTE_TYPES.include?(n['type']) }
                        .flat_map { |n| [n['content'], Array(n['subnotes']).map { |s| s['content'] }] }
                        .flatten.compact.join(' ').gsub(/<[^>]+>/, ' ').gsub(/\s+/, ' ').strip[0, 300]
end

def side(client, agent)
  found = client.get('/search', { query: { q: "agent_uris:\"#{agent['uri']}\"", page: 1, page_size: 4, fields: %w[uri] } }).parsed
  records = found['results'].map do |d|
    rec = AgentWrites.fetch(client, d['uri']) || {}
    link = Array(rec['linked_agents']).find { |l| l['ref'] == agent['uri'] } || {}
    coll = rec.dig('resource', 'ref') && AgentWrites.fetch(client, rec.dig('resource', 'ref'))
    { 'uri' => d['uri'], 'title' => rec['title'] || rec['display_string'], 'role' => link['role'],
      'dates' => Array(rec['dates']).filter_map { |x| x['expression'] || x['begin'] }.first, 'notes' => notes(rec),
      'collection' => coll && "#{coll['id_0']} #{coll['title']}" }
  end
  name = AgentForms.authorized_name(agent)
  { 'uri' => agent['uri'], 'title' => agent['title'], 'source' => name['source'], 'authority_id' => name['authority_id'],
    'existence' => AgentForms.existence_dates(agent), 'linked_total' => found['total_hits'], 'records' => records }
end

File.open(OUTPUT, 'w') do |out|
  File.open(BATCH, 'w') do |txt|
    pairs.each_with_index do |g, i|
      a, b = g.map { |r| side(client, agents[r['uri']]) }
      out.puts({ 'group' => g.first['group'], 'a' => a, 'b' => b }.to_json)
      txt.puts "### #{g.first['group']}"
      [['A', a], ['B', b]].each do |label, s|
        txt.puts "#{label}: #{s['uri']} \"#{s['title']}\" (#{s['source']} #{s['authority_id']}; dates #{s['existence'] || '-'}; #{s['linked_total']} linked)"
        s['records'].each do |r|
          txt.puts "  - [#{r['role']}] \"#{r['title'].to_s[0, 120]}\" (#{r['dates'] || 'no date'})#{" in #{r['collection'].to_s[0, 90]}" if r['collection']}"
          txt.puts "    note: #{r['notes']}" unless r['notes'].to_s.empty?
        end
      end
      txt.puts
      puts "  #{i + 1}/#{pairs.size}" if ((i + 1) % 20).zero?
    end
  end
end
puts "-> #{OUTPUT}\n-> #{BATCH}"
