# frozen_string_literal: true

require 'csv'
require 'fileutils'
require 'json'
require_relative 'agent_forms'
require_relative 'lookup_cache'
require_relative 'lc_names'
require_relative 'viaf_lookup'
require_relative 'wikidata_lookup'

$stdout.sync = true
EXPORT = ARGV.find { |a| !a.start_with?('--') } || File.join(__dir__, 'agents_full.jsonl')
OFFLINE = ARGV.include?('--offline')
ONLY = ARGV.find { |a| a.start_with?('--only=') }&.split('=', 2)&.last
CACHE_DIR = File.join(__dir__, 'authority_cache')
FileUtils.mkdir_p(CACHE_DIR)
LC_OPTS = { threads: 4, throttle: 0.25 }.freeze

wikidata = LookupCache::Store.new(File.join(CACHE_DIR, 'wikidata_by_viaf.json'))
lc_records = LookupCache::Store.new(File.join(CACHE_DIR, 'lc_records.json'))
lc_labels = LookupCache::Store.new(File.join(CACHE_DIR, 'lc_labels.json'))

def skip?(label, phase, store, keys)
  if ONLY && ONLY != phase
    puts "#{label}: skipped (--only=#{ONLY})"
    return true
  end
  return false unless OFFLINE

  puts "#{label}: #{keys.compact.uniq.count { |k| !store.key?(k) }} not cached (offline, skipped)"
  true
end

def fill(keys, store, label, phase: 'lc', &)
  LookupCache.fill(keys, store, label: label, **LC_OPTS, &) unless skip?(label, phase, store, keys)
end

puts "Process started: #{Time.now}"
agents = File.foreach(EXPORT, encoding: 'utf-8').map { |l| JSON.parse(l) }
puts "#{agents.size} agents from #{EXPORT}"

ids = agents.map do |agent|
  aid = AgentForms.authorized_name(agent)['authority_id'].to_s
  viaf_like = aid.match?(/viaf/i)
  { agent: agent, viaf: viaf_like ? ViafLookup.viaf_id(aid) : nil, lccn: viaf_like ? nil : LcNames.lccn(aid) }
end

viaf_ids = ids.map { |i| i[:viaf] }
unless skip?('Wikidata by VIAF id', 'wikidata', wikidata, viaf_ids)
  LookupCache.fill_batches(viaf_ids, wikidata, label: 'Wikidata by VIAF id',
                                               batch_size: WikidataLookup::BATCH_SIZE) { |batch| WikidataLookup.by_viaf(batch) }
end

wd_lccns = ->(viaf) { Array(wikidata[viaf]&.fetch('lc', nil)) }
fill(ids.map { |i| i[:lccn] } + ids.flat_map { |i| i[:viaf] ? wd_lccns.call(i[:viaf]) : [] }, lc_records, 'LC records') do |lccn|
  LcNames.fetch_record(lccn)
end

by_name = ids.select { |i| i[:lccn].nil? && (i[:viaf].nil? || Array(wikidata[i[:viaf]]&.fetch('lc', nil)).empty?) }
forms = by_name.flat_map { |i| AgentForms.label_candidates(i[:agent]) }
fill(forms, lc_labels, 'LCNAF label lookups') { |form| LcNames.label_lookup(form) }
fill(forms.filter_map { |f| lc_labels[f]&.fetch('lccn') }, lc_records, 'LC records for label hits') do |lccn|
  LcNames.fetch_record(lccn)
end

dated = Dir[File.join(__dir__, 'context_review', 'verdicts_dated_*.csv')].flat_map do |f|
  CSV.read(f, headers: true, encoding: 'bom|utf-8').filter_map { |r| LcNames.lccn(r['lc_uri']) }
end
fill(dated, lc_records, 'LC records for dated-heading matches') { |lccn| LcNames.fetch_record(lccn) }

replacements = lc_records.values.select { |r| r['deprecated'] }.flat_map { |r| r['use_instead'] }
fill(replacements, lc_records, 'LC replacement records') { |lccn| LcNames.fetch_record(lccn) }

puts "Cache sizes: Wikidata #{wikidata.size}, LC records #{lc_records.size}, LC labels #{lc_labels.size}"
puts "Process ended: #{Time.now}"
