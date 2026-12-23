# frozen_string_literal: true

require_relative 'agent_writes'

$stdout.sync = true
CLASSIFIED = File.join(__dir__, 'agents_classified.csv')
OUTPUT = File.join(__dir__, 'review_context.jsonl')
MAX_TITLES = 3

def review?(row)
  [row['hold_reason'], row['review_reason'], row['structural_review']].any? { |v| !v.to_s.empty? } ||
    row['authority_mode'] == 'review'
end

client = AgentWrites.client
rows = AgentWrites.read_csv(CLASSIFIED).select { |r| review?(r) && r['held'] != 'true' }
AgentWrites.banner('gather_review_context', rows.size)
repos = client.get('/repositories').parsed.to_h { |r| [r['uri'], r['repo_code']] }
resources = {}
resource = lambda do |uri|
  resources[uri] ||= begin
    res = client.get(uri).parsed
    { 'id' => [res['id_0'], res['id_1'], res['id_2']].compact.join('.'), 'title' => res['title'] }
  end
end

File.open(OUTPUT, 'w') do |out|
  rows.each_with_index do |row, i|
    found = client.get('/search', { query: { q: "agent_uris:\"#{row['uri']}\"", page: 1, page_size: 25,
                                             fields: %w[uri title primary_type repository resource related_resource_uris] } }).parsed
    docs = Array(found['results'])
    collections = docs.flat_map do |d|
      d['primary_type'] == 'resource' ? [d['uri']] : [d['resource'], *Array(d['related_resource_uris']).first(1)].compact.first(1)
    end.compact.uniq.first(5).map(&resource)
    out.puts({
      'uri' => row['uri'], 'linked_total' => found['total_hits'],
      'repositories' => docs.map { |d| repos[d['repository']] }.compact.uniq,
      'collections' => collections,
      'titles' => docs.first(MAX_TITLES).map { |d| d['title'] }
    }.to_json)
    puts "  #{i + 1}/#{rows.size} #{Time.now.strftime('%H:%M')}" if ((i + 1) % 200).zero?
  end
end
puts "-> #{OUTPUT}"
