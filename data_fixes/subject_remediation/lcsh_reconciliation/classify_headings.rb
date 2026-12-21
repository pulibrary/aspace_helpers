# frozen_string_literal: true

# Stage 4 of the LCSH reconciliation: bucket every heading and write the reports.
#
# Produces four files:
#
#   headings_tier1_apply.csv   structural splits safe to automate (stage 5 input)
#   headings_tier2_review.csv  resolved, but a human should choose
#   headings_tier3_report.csv  the issue 2 report -- diagnosed, no writes proposed
#   headings_no_change.csv     already correct; listed so the numbers reconcile
#
# Read-only. Requires stage 2 and stage 3 to have run.
#
#   bundle exec ruby classify_headings.rb [export.csv]

require 'csv'
require 'json'
require_relative 'heading_classifier'
require_relative 'lcnaf_lookup'
require_relative 'subject_export'
require_relative 'subject_normalizer'

CACHE_DIR = File.join(__dir__, 'authority_cache')
INDEX_PATH = File.join(CACHE_DIR, 'authority_index.json')
LCNAF_CACHE_PATH = File.join(CACHE_DIR, 'lcnaf_cache.json')
AAT_INDEX_PATH = File.join(CACHE_DIR, 'aat_index.json')
GEOGRAPHIC_CACHE_PATH = File.join(CACHE_DIR, 'lcnaf_geographic_cache.json')

export_path = ARGV[0] || File.join(__dir__, '..', '..', '..', 'reports',
                                   'subject_remediation', 'subjects_test.csv')

abort "Missing #{INDEX_PATH}; run build_authority_index.rb first." unless File.exist?(INDEX_PATH)

puts "Process started: #{Time.now}"

index = JSON.parse(File.read(INDEX_PATH, encoding: 'utf-8'))
lcnaf_cache = LcnafLookup::Cache.new(LCNAF_CACHE_PATH)
lcnaf = Hash.new { |_h, k| lcnaf_cache[k] }
geographic_cache = LcnafLookup::Cache.new(GEOGRAPHIC_CACHE_PATH)
geographic_names = Hash.new { |_h, k| geographic_cache[k] }
puts "#{index.count} indexed labels, #{lcnaf_cache.size} cached LCNAF lookups, " \
     "#{geographic_cache.size} placehood checks"

subjects = SubjectExport.load(export_path)
puts "#{subjects.count} subjects loaded"

# Optional: a cataloguer's standing answers for genuinely ambiguous segments.
# Fill in the term_type column of segment_decisions_needed.csv and save it here.
DECISIONS_PATH = File.join(__dir__, 'segment_decisions.csv')
decisions = {}
if File.exist?(DECISIONS_PATH)
  CSV.parse(File.read(DECISIONS_PATH, encoding: 'bom|utf-8'), headers: true).each do |row|
    next if row['term_type'].to_s.strip.empty?

    decisions[SubjectNormalizer.match_key(row['segment'])] = row['term_type'].strip
  end
end
puts "#{decisions.count} segment decisions loaded from #{File.basename(DECISIONS_PATH)}"

aat = File.exist?(AAT_INDEX_PATH) ? JSON.parse(File.read(AAT_INDEX_PATH, encoding: 'utf-8')) : {}
puts "#{aat.count} AAT labels indexed"

# Names a cataloguer has ruled are subjects, though LCNAF holds a person by that name
# (Kashmir, Hare Krishna -- decision 2026-10-09). Columns: name, reason, added.
NOT_AGENTS_PATH = File.join(__dir__, 'not_agents.csv')
not_agents = if File.exist?(NOT_AGENTS_PATH)
               CSV.read(NOT_AGENTS_PATH, headers: true, encoding: 'bom|utf-8')
                  .filter_map { |row| SubjectNormalizer.match_key(row['name'].to_s) unless row['name'].to_s.strip.empty? }.to_set
             else
               Set.new
             end
puts "#{not_agents.size} name(s) ruled not to be agents (#{File.basename(NOT_AGENTS_PATH)})"

verdicts = subjects.map do |subject|
  HeadingClassifier.classify(subject, index: index, lcnaf: lcnaf, decisions: decisions,
                             geographic_names: geographic_names, aat: aat, not_agents: not_agents)
end

def pct(part, whole)
  whole.zero? ? '0.0' : ((100.0 * part) / whole).round(1).to_s
end

HEADERS = %w[uri source stringy category pipeline_edit_pending notes current_terms
             proposed_terms authority_id established_uri source_mismatch
             proposed_terms_json].freeze

def row_for(verdict)
  [
    verdict.subject.uri,
    verdict.subject.source,
    verdict.subject.stringy?,
    verdict.category,
    # Whether the PIPELINE has a term rewrite queued -- not whether a human has work
    # to do. False means only that current == proposed. That happens in two quite
    # different situations:
    #
    #   * an approved review row that has since been applied -- genuinely done
    #   * a diagnosis category such as geographic_subdivision_not_permitted, where the
    #     record is already well-formed structurally but the heading itself is
    #     questionable ("Literature--United States" should be "American literature").
    #     Those still need a cataloguer, and the pipeline never had a proposal.
    #
    # Named for what it measures, so the second case is not mistaken for "done".
    verdict.changed?,
    verdict.notes.join('; '),
    verdict.current_display,
    verdict.proposed_display,
    verdict.authority_id,
    verdict.established_uri,
    HeadingClassifier.source_mismatch(verdict),
    # The display column above is for reading; this is what apply_terms.rb consumes.
    verdict.proposed_terms.map { |t| { 'term' => t[:term], 'term_type' => t[:term_type] } }.to_json
  ]
end

{
  HeadingClassifier::TIER_AUTO => 'headings_tier1_apply.csv',
  HeadingClassifier::TIER_REVIEW => 'headings_tier2_review.csv',
  HeadingClassifier::TIER_REPORT => 'headings_tier3_report.csv',
  HeadingClassifier::TIER_NO_CHANGE => 'headings_no_change.csv'
}.each do |tier, filename|
  rows = verdicts.select { |v| v.tier == tier }
  path = File.join(__dir__, filename)
  CSV.open(path, 'w', write_headers: true, headers: HEADERS) do |csv|
    rows.sort_by { |v| [v.category.to_s, v.subject.uri.to_s] }.each { |v| csv << row_for(v) }
  end
  puts "  #{filename.ljust(28)} #{rows.count} rows"
end

puts
puts '=== TIERS ==='
verdicts.group_by(&:tier).sort_by { |_, v| -v.length }.each do |tier, list|
  puts "  #{tier.ljust(14)} #{list.length.to_s.rjust(6)}  (#{pct(list.length, verdicts.count)}%)"
end

puts
puts '=== CATEGORIES ==='
verdicts.group_by { |v| [v.tier, v.category] }.sort_by { |_, v| -v.length }.each do |(tier, category), list|
  puts "  #{tier.ljust(14)} #{category.to_s.ljust(38)} #{list.length.to_s.rjust(6)}"
end

stringy = verdicts.select { |v| v.subject.stringy? }
puts
puts '=== STRINGY HEADINGS (the issue 1 population) ==='
puts "  total: #{stringy.count}"
stringy.group_by(&:tier).sort_by { |_, v| -v.length }.each do |tier, list|
  puts "  #{tier.ljust(14)} #{list.length.to_s.rjust(6)}  (#{pct(list.length, stringy.count)}%)"
end

mismatches = verdicts.count { |v| HeadingClassifier.source_mismatch(v) }
puts
puts "source values contradicted by where the heading resolved: #{mismatches}"
puts "Process ended: #{Time.now}"
