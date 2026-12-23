# frozen_string_literal: true

require 'csv'
require 'json'
require_relative 'agent_classifier'
require_relative '../../subject_remediation/lcsh_reconciliation/hold_list'

$stdout.sync = true
EXPORT = ARGV.first || File.join(__dir__, 'agents_full.jsonl')
CACHE_DIR = File.join(__dir__, 'authority_cache')
OUTPUT = File.join(__dir__, 'agents_classified.csv')
COUNTS = File.join(__dir__, 'category_counts.csv')
HOLD_LIST = File.join(__dir__, 'hold_list.csv')
VERDICTS = Dir[File.join(__dir__, 'context_review', 'verdicts_*.csv')].reject { |f| File.basename(f).start_with?('verdicts_dated_') }.sort
DATED = Dir[File.join(__dir__, 'context_review', 'verdicts_dated_*.csv')].sort
NAME_CHECKS = Dir[File.join(__dir__, 'context_review', 'name_checks_*.csv')].sort

def load_cache(name)
  path = File.join(CACHE_DIR, name)
  File.exist?(path) ? JSON.parse(File.read(path, encoding: 'utf-8')) : {}
end

agents = File.foreach(EXPORT, encoding: 'utf-8').map { |l| JSON.parse(l) }
classifier = AgentClassifier.new(agents,
                                 wikidata: load_cache('wikidata_by_viaf.json'),
                                 lc_records: load_cache('lc_records.json'),
                                 lc_labels: load_cache('lc_labels.json'),
                                 held: HoldList.uris(HOLD_LIST),
                                 context_verdicts: VERDICTS.flat_map { |f| CSV.read(f, headers: true, encoding: 'bom|utf-8').map(&:to_h) }
                                                           .to_h { |r| [r['uri'], r] },
                                 dated_matches: DATED.flat_map { |f| CSV.read(f, headers: true, encoding: 'bom|utf-8').map(&:to_h) }
                                                     .to_h { |r| [r['uri'], r] },
                                 name_checks: NAME_CHECKS.flat_map { |f| CSV.read(f, headers: true, encoding: 'bom|utf-8').map(&:to_h) }
                                                         .to_h { |r| [r['uri'], r] })

rows = agents.map { |agent| classifier.classify(agent) }
CSV.open(OUTPUT, 'w', write_headers: true, headers: rows.first.keys) { |csv| rows.each { |r| csv << r.values } }

counts = rows.flat_map { |r| r['categories'].split(';') }.tally.sort_by { |_, n| -n }
CSV.open(COUNTS, 'w', write_headers: true, headers: %w[category agents]) { |csv| counts.each { |c| csv << c } }

puts "#{rows.size} agents classified -> #{OUTPUT}"
puts "\nauthority actions:"
rows.group_by { |r| [r['authority_action'], r['authority_mode']] }.sort_by { |_, v| -v.size }
    .each { |(action, mode), v| puts format('  %-22s %-7s %6d', action, mode, v.size) }
puts "\nhold reasons:"
rows.filter_map { |r| r['hold_reason'] }.tally.sort_by { |_, n| -n }.each { |k, n| puts format('  %-45s %6d', k, n) }
puts "\nstructural basis (auto):"
rows.flat_map { |r| r['structural_basis'].split(';') }.tally.each { |k, n| puts format('  %-22s %6d', k, n) }
puts "\ncontext check (undated personal names matched on the name alone):"
rows.filter_map { |r| r['context_verdict'] }.tally.each { |k, n| puts format('  %-22s %6d', k, n) }
puts "\nname changes after automatic fixes: #{rows.count { |r| r['name_changes'] }}"
puts "\ncategories:"
counts.each { |k, n| puts format('  %-35s %6d', k, n) }
