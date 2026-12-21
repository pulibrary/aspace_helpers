# frozen_string_literal: true

require 'archivesspace/client'
require 'active_support/all'
require 'csv'
require 'json'
require_relative '../../../helper_methods'
require_relative '../../subject_remediation/lcsh_reconciliation/aspace_connection'
require_relative 'agent_forms'
require_relative 'lc_evidence'
require_relative 'wikidata_lookup'

$stdout.sync = true
ENVIRONMENT = ASpaceConnection.environment
CLASSIFIED = File.join(__dir__, 'agents_classified.csv')
EXPORT = File.join(__dir__, 'agents_full.jsonl')
OUTPUT = File.join(__dir__, "context_evidence_#{'recheck_' if ARGV.include?('--recheck')}#{Time.now.strftime('%Y%m%d_%H%M')}.jsonl")
VERDICTS = Dir[File.join(__dir__, 'context_review', 'verdicts_*.csv')].reject { |f| File.basename(f).start_with?('verdicts_dated_') }.sort
CACHE = File.join(__dir__, 'authority_cache', 'lc_evidence.json')
NAME_ROUTES = %w[viaf_name label].freeze
RECHECK = ARGV.include?('--recheck')
MAX_RECORDS = RECHECK ? 8 : 3
NOTE_TYPES = %w[bioghist scopecontent abstract].freeze
NOTE_LIMIT = RECHECK ? 1000 : 700
WIKIDATA_CACHE = File.join(__dir__, 'authority_cache', 'wikidata_by_lccn.json')

def needs_context?(row)
  NAME_ROUTES.include?(row['route']) && row['type'] == 'agent_person' && !row['lc_uri'].to_s.empty? &&
    !row['lc_label'].to_s.match?(AgentForms::YEAR) &&
    (row['authority_mode'] == 'auto' || row['review_reason'].to_s.start_with?('context_'))
end

def note_text(record)
  Array(record['notes']).select { |n| NOTE_TYPES.include?(n['type']) }.flat_map do |note|
    [note['content'], Array(note['subnotes']).map { |s| s['content'] }]
  end.flatten.compact.join(' ').gsub(/<[^>]+>/, ' ').gsub(/\s+/, ' ').strip[0, NOTE_LIMIT]
end

judged = VERDICTS.flat_map { |f| CSV.read(f, headers: true, encoding: 'bom|utf-8').map(&:to_h) }
                 .to_h { |v| [v['uri'], v['lc_uri']] }
candidates = CSV.read(CLASSIFIED, headers: true, encoding: 'bom|utf-8').map(&:to_h).select { |r| needs_context?(r) }
rows = if RECHECK
         candidates.select { |r| %w[context_unclear context_not_checked].include?(r['review_reason']) }
       else
         candidates.reject { |r| judged[r['uri']] && judged[r['uri']] == r['lc_uri'] }
       end
agents = File.foreach(EXPORT, encoding: 'utf-8').map { |l| JSON.parse(l) }.to_h { |a| [a['uri'], a] }
puts "#{candidates.size} undated personal-name matches made on the name alone; " \
     "#{candidates.size - rows.size} already judged against the same LC record, #{rows.size} to gather"
exit if rows.empty?

evidence = LookupCache::Store.new(CACHE)
lccns = rows.map { |r| LcNames.lccn(r['lc_uri']) }
LookupCache.fill(lccns, evidence, label: 'LC evidence', threads: 4, throttle: 0.25) { |lccn| LcEvidence.fetch(lccn) }
waiting = rows.reject { |r| evidence.key?(LcNames.lccn(r['lc_uri'])) }
puts "#{waiting.size} left out: their LC record could not be fetched; run again for them later" if waiting.any?
rows -= waiting
lccns = rows.map { |r| LcNames.lccn(r['lc_uri']) }
wikidata = LookupCache::Store.new(WIKIDATA_CACHE)
if RECHECK
  LookupCache.fill_batches(lccns, wikidata, label: 'Wikidata by LCCN', batch_size: 100) { |batch| WikidataLookup.by_lccn(batch) }
end

@client = ASpaceConnection.connect(ENVIRONMENT)
@resources = {}

def get(uri)
  attempts = 0
  begin
    @client.get(uri).parsed
  rescue StandardError => e
    attempts += 1
    raise e if attempts > 3

    sleep(attempts * 2)
    retry
  end
end

def resource_context(uri)
  @resources[uri] ||= begin
    res = get(uri)
    { 'title' => res['title'], 'id' => [res['id_0'], res['id_1']].compact.join('.'), 'notes' => note_text(res),
      'dates' => Array(res['dates']).filter_map { |d| d['expression'] || [d['begin'], d['end']].compact.join('-').presence }.first }
  end
end

def record_context(uri, agent_uri)
  rec = get(uri)
  link = Array(rec['linked_agents']).find { |l| l['ref'] == agent_uri } || {}
  context = { 'uri' => uri, 'title' => rec['title'] || rec['display_string'],
              'dates' => Array(rec['dates']).filter_map { |d| d['expression'] || [d['begin'], d['end']].compact.join('-').presence }.first,
              'role' => link['role'], 'relator' => link['relator'], 'notes' => note_text(rec) }
  context['collection'] = resource_context(rec.dig('resource', 'ref')) if rec.dig('resource', 'ref')
  context
end

File.open(OUTPUT, 'w') do |out|
  rows.each_with_index do |row, i|
    agent = agents[row['uri']] || {}
    found = @client.get('/search', { query: { q: "agent_uris:\"#{row['uri']}\"", page: 1, page_size: MAX_RECORDS,
                                              fields: %w[uri] } }).parsed
    records = found['results'].map { |d| record_context(d['uri'], row['uri']) }
    out.puts({
      'uri' => row['uri'], 'heading' => row['current_heading'], 'route' => row['route'], 'source' => row['source'],
      'agent_dates' => row['existence_dates'], 'agent_notes' => note_text(agent),
      'linked_total' => found['total_hits'], 'linked' => records,
      'lc_uri' => row['lc_uri'], 'lc' => evidence[LcNames.lccn(row['lc_uri'])],
      'wikidata' => RECHECK ? wikidata[LcNames.lccn(row['lc_uri'])] : nil
    }.compact.to_json)
    puts "  #{i + 1}/#{rows.size} #{Time.now.strftime('%H:%M')}" if ((i + 1) % 100).zero?
  end
end
puts "-> #{OUTPUT}"
