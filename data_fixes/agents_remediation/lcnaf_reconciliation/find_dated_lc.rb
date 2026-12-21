# frozen_string_literal: true

require 'csv'
require 'json'
require 'uri'
require_relative 'agent_forms'
require_relative 'lookup_cache'
require_relative 'lc_names'
require_relative 'lc_evidence'

$stdout.sync = true
CLASSIFIED = File.join(__dir__, 'agents_classified.csv')
CACHE = File.join(__dir__, 'authority_cache', 'lc_suggest.json')
EVIDENCE_CACHE = File.join(__dir__, 'authority_cache', 'lc_evidence.json')
OUTPUT = File.join(__dir__, "dated_evidence_#{Time.now.strftime('%Y%m%d_%H%M')}.jsonl")
SUGGEST = 'https://id.loc.gov/authorities/names/suggest2/?searchtype=leftanchored&rdftype=PersonalName&count=50&q='
EVIDENCE_FILES = Dir[File.join(__dir__, '**', 'context_evidence*.jsonl')]

def base(label) = AgentForms.word_key(label.to_s.sub(/,?\s*(?:\d{4}|-\d{4}|approximately|active|born|died|b\.|d\.|fl\.).*\z/, ''))

def fits?(label, years)
  life = label.scan(/\b(1\d{3}|20\d{2})\b/).flatten.map(&:to_i)
  return false if life.empty?
  return true if years.empty?

  born = life.first
  died = life[1] || (born + 100)
  years.all? { |y| y >= born + 10 && y <= died + 5 }
end

rows = CSV.read(CLASSIFIED, headers: true, encoding: 'bom|utf-8').map(&:to_h).select { |r| r['review_reason'] == 'context_different' }
ours = {}
EVIDENCE_FILES.each do |f|
  File.foreach(f, encoding: 'utf-8') do |l|
    e = JSON.parse(l)
    ours[e['uri']] ||= e
  end
end
puts "#{rows.size} 'different person' matches; record context on file for #{rows.count { |r| ours[r['uri']] }}"

suggest = LookupCache::Store.new(CACHE)
LookupCache.fill(rows.map { |r| r['lc_label'] }, suggest, label: 'LCNAF dated-name searches', threads: 3, throttle: 0.3) do |label|
  res = Http.get(SUGGEST + URI.encode_www_form_component(label), accept: 'application/json')
  raise "HTTP #{res.code}" unless res.code == '200'

  Array(JSON.parse(res.body)['hits']).map { |h| { 'label' => h['aLabel'], 'lccn' => LcNames.lccn(h['uri']) } }
end

found = rows.filter_map do |r|
  context = ours[r['uri']] or next
  years = Array(context['linked']).filter_map { |x| x['dates'].to_s[/\b(1\d{3}|20\d{2})\b/]&.to_i }
  name = base(r['lc_label'])
  candidates = Array(suggest[r['lc_label']]).select do |h|
    h['lccn'] && h['label'] != r['lc_label'] && base(h['label']) == name && h['label'].match?(AgentForms::YEAR) && fits?(h['label'], years)
  end.uniq { |h| h['lccn'] }
  [r, context, candidates.first] if candidates.size == 1
end
puts "exactly one dated candidate that fits our records' dates: #{found.size}"

evidence = LookupCache::Store.new(EVIDENCE_CACHE)
LookupCache.fill(found.map { |_, _, c| c['lccn'] }, evidence, label: 'LC evidence', threads: 4, throttle: 0.25) do |lccn|
  LcEvidence.fetch(lccn)
end
File.open(OUTPUT, 'w') do |out|
  found.each do |_r, context, candidate|
    out.puts(context.merge('route' => 'dated_search', 'lc_uri' => LcNames.uri(candidate['lccn']),
                           'lc' => evidence[candidate['lccn']]).to_json)
  end
end
puts "-> #{OUTPUT}"
