# frozen_string_literal: true

# Stage 4.5 of the LCSH reconciliation: work out which subjects become duplicates
# once tier 1 is applied, and plan the merges.
#
# Models the post-normalization state of every subject -- tier 1 records take their
# proposed terms, everything else keeps what it has -- then groups by ArchivesSpace's
# own uniqueness key. Any group of two or more is a merge.
#
# Read-only. Requires stage 1 and stage 4 output.
#
#   bundle exec ruby plan_merges.rb [export.csv]
#
# Writes merge_plan.csv (input to apply_merges.rb) and, for convenience,
# tier1_after_merges.csv -- the tier 1 rows still worth applying once the merges have
# happened, with the case-only no-ops dropped.
#
# Records outside tier 1 are modelled with their punctuation tidied
# (SubjectNormalizer.tidy_term), so "Letters.." and "Letters" group together. Only a
# merge survivor is actually rewritten that way: it joins tier1_after_merges.csv as a
# punctuation_cleanup row. Groups that may not merge across sources go to
# held_merges.csv, and their pending edits are dropped, since ArchivesSpace would
# refuse them as duplicates.

require 'csv'
require 'json'
require_relative 'duplicate_detector'
require_relative 'subject_export'
require_relative 'subject_normalizer'
require_relative 'hold_list'

export_path = ARGV[0] || File.join(__dir__, 'subjects_full.csv')
TIER1_PATH = File.join(__dir__, 'headings_tier1_apply.csv')
# Every classify_headings.rb report, read for the category: it says whether LC
# establishes the heading, which gates cross-source merges into LC records.
REPORT_PATHS = %w[headings_tier1_apply.csv headings_no_change.csv
                  headings_tier2_review.csv headings_tier3_report.csv].map { |f| File.join(__dir__, f) }
LC_VALID_CATEGORIES = %w[established_heading validly_constructed].freeze
HELD_PATH = File.join(__dir__, 'held_merges.csv')
# Tier 2 rows a cataloguer has reviewed and signed off. Treated exactly like tier 1
# from here on -- crucially including duplicate-collision modelling, since these
# headings normalize too and can collide with each other or with tier 1.
APPROVED_PATH = File.join(__dir__, 'review_approved.csv')
MERGE_PLAN_PATH = File.join(__dir__, 'merge_plan.csv')
TIER1_AFTER_PATH = File.join(__dir__, 'tier1_after_merges.csv')

abort "Missing #{TIER1_PATH}; run classify_headings.rb first." unless File.exist?(TIER1_PATH)

puts "Process started: #{Time.now}"

subjects = SubjectExport.load(export_path)
puts "#{subjects.count} subjects loaded"

tier1 = CSV.parse(File.read(TIER1_PATH, encoding: 'bom|utf-8'), headers: true)
approved = File.exist?(APPROVED_PATH) ? CSV.parse(File.read(APPROVED_PATH, encoding: 'bom|utf-8'), headers: true) : []
puts "#{approved.count} approved review rows from #{File.basename(APPROVED_PATH)}" if approved.any?
# CSV::Table#to_a puts the header array first; map to get CSV::Row objects only.
# An approved row supersedes tier 1's row for the same record: queuing both writes
# the record twice from two different proposals (2026-10-09: 15 records).
approved_uris = approved.map { |row| row['uri'] }.to_set
all_rows = tier1.reject { |row| approved_uris.include?(row['uri']) } + approved.map { |row| row }

proposals = {}
all_rows.each do |row|
  terms = JSON.parse(row['proposed_terms_json'].to_s).map do |t|
    { term: t['term'], term_type: t['term_type'] }
  end
  proposals[row['uri']] = { terms: terms, row: row }
rescue JSON::ParserError
  next
end
puts "#{proposals.count} proposals to apply (tier 1 + approved review)"

category_by_uri = {}
REPORT_PATHS.each do |path|
  next unless File.exist?(path)

  CSV.foreach(path, headers: true, encoding: 'bom|utf-8') { |row| category_by_uri[row['uri']] = row['category'] }
end

current_by_uri = subjects.to_h { |s| [s.uri, s.terms.map { |t| { term: t[:term].to_s, term_type: t[:term_type] } }] }

# Punctuation-only tidy of a record's current terms. A term that would tidy to
# nothing keeps its original text.
def tidied(terms)
  terms.map do |t|
    tidy = SubjectNormalizer.tidy_term(t[:term])
    { term: tidy.empty? ? t[:term] : tidy, term_type: t[:term_type] }
  end
end

# Post-normalization state: tier 1 records take their proposed terms, everything
# else its punctuation-tidied current terms.
records = subjects.map do |subject|
  current = current_by_uri[subject.uri]
  proposed = proposals[subject.uri]&.fetch(:terms, nil)
  modelled = proposed || tidied(current)
  DuplicateDetector::Record.new(
    uri: subject.uri,
    terms: modelled,
    usage: subject.used.length,
    authority_id: subject.authority_id,
    changed: modelled != current,
    source: subject.source,
    lc_valid: LC_VALID_CATEGORIES.include?(category_by_uri[subject.uri])
  )
end

plans, holds = DuplicateDetector.resolve(records)

# Records on the hold list are never written or merged. A merge group touching one is
# dropped whole: merging the rest of the group could still delete or re-point around it.
HELD = HoldList.uris
on_hold_groups = plans.select { |p| ([p.destination] + p.candidates).any? { |r| HELD.include?(r.uri) } }
plans -= on_hold_groups
puts "#{HELD.size} record(s) on the hold list; #{on_hold_groups.size} merge group(s) left out because of it" if HELD.any?

CSV.open(MERGE_PLAN_PATH, 'w',
         write_headers: true,
         headers: %w[group_size canonical_form merge_destination destination_source destination_usage
                     destination_needs_update merge_candidates candidate_sources candidates_usage
                     candidate_current_forms]) do |csv|
  plans.each do |plan|
    csv << [
      plan.size,
      plan.destination.display,
      plan.destination.uri,
      plan.destination.source,
      plan.destination.usage,
      plan.destination.changed,
      plan.candidates.map(&:uri).join(' '),
      plan.candidates.map(&:source).join(' '),
      plan.usage_moved,
      plan.candidates.map { |c| "#{c.uri}=#{(current_by_uri[c.uri] || []).map { |t| t[:term] }.join('--')}" }.join(' | ')
    ]
  end
end

victims = plans.flat_map { |plan| plan.candidates.map(&:uri) }.to_set

# Held groups: every record that survives the same-source merges stays distinct, so
# an edit bringing it into the shared form would be refused. Report and drop those.
held_uris = holds.flat_map { |hold| hold.records.map(&:uri) }.reject { |uri| victims.include?(uri) }.to_set
CSV.open(HELD_PATH, 'w', write_headers: true,
                         headers: %w[group canonical_form uri source category current_terms usage]) do |csv|
  holds.each_with_index do |hold, i|
    hold.records.reject { |r| victims.include?(r.uri) }.each do |r|
      csv << [i + 1, hold.display, r.uri, r.source, category_by_uri[r.uri],
              (current_by_uri[r.uri] || []).map { |t| "#{t[:term]} (#{t[:term_type]})" }.join(' | '), r.usage]
    end
  end
end

# Merge survivors outside tier 1 whose punctuation needs tidying: queued for
# apply_terms.rb alongside tier 1, as category punctuation_cleanup.
record_by_uri = records.to_h { |r| [r.uri, r] }
subject_by_uri = subjects.to_h { |s| [s.uri, s] }
cleanup_rows = plans.map(&:destination).filter_map do |dest|
  next if proposals.key?(dest.uri) || held_uris.include?(dest.uri) || !dest.changed

  current = current_by_uri[dest.uri]
  next if DuplicateDetector.case_only_change?(current, dest.terms)

  values = {
    'uri' => dest.uri, 'source' => subject_by_uri[dest.uri].source, 'category' => 'punctuation_cleanup',
    'pipeline_edit_pending' => 'true',
    'current_terms' => current.map { |t| "#{t[:term]} (#{t[:term_type]})" }.join(' | '),
    'proposed_terms' => dest.display,
    'proposed_terms_json' => dest.terms.map { |t| { term: t[:term], term_type: t[:term_type] } }.to_json
  }
  CSV::Row.new(tier1.headers, tier1.headers.map { |h| values[h] })
end
puts "#{cleanup_rows.count} merge survivors outside tier 1 queued for punctuation cleanup"

# Rows still worth applying: not being deleted by a merge, not held, not a case-only
# edit that ArchivesSpace would silently discard, and not already in the proposed
# state. The last case matters for approved review rows, which keep their category
# after being written and would otherwise be re-posted identically on every
# subsequent run.
case_only = 0
no_change = 0
held_dropped = 0
gone = 0
on_hold = 0
kept = (all_rows + cleanup_rows).reject do |row|
  next true if victims.include?(row['uri'])

  if HELD.include?(row['uri'])
    on_hold += 1
    next true
  end

  # An approved review row can outlive its record: merged away on an earlier pass, it
  # is absent from the export but would still look "to apply" (2026-10-09: 18 rows).
  unless current_by_uri.key?(row['uri'])
    gone += 1
    next true
  end

  if held_uris.include?(row['uri']) && record_by_uri[row['uri']]&.changed
    held_dropped += 1
    next true
  end

  current = current_by_uri[row['uri']] || []
  proposed = proposals.dig(row['uri'], :terms) || record_by_uri[row['uri']]&.terms || []
  if current == proposed
    no_change += 1
    true
  elsif DuplicateDetector.case_only_change?(current, proposed)
    case_only += 1
    true
  else
    false
  end
end

# Written field-by-field against the CURRENT header. review_approved.csv is a
# snapshot a cataloguer saved earlier, so it can carry an older column set -- writing
# a CSV::Row straight through places fields positionally and silently shifts
# everything after the first differing column, which blanked proposed_terms_json and
# then killed the apply run.
CSV.open(TIER1_AFTER_PATH, 'w', write_headers: true, headers: tier1.headers) do |csv|
  kept.each { |row| csv << tier1.headers.map { |h| row.headers.include?(h) ? row[h] : nil } }
end
stale = kept.count { |row| !row.headers.include?('proposed_terms_json') || row['proposed_terms_json'].nil? }
puts "  WARNING: #{stale} row(s) carry no proposed_terms_json and will be skipped" if stale.positive?

puts
puts '=== MERGE PLAN ==='
puts "  duplicate groups:            #{plans.count}"
puts "  records involved:            #{plans.sum(&:size)}"
puts "  records to be deleted:       #{plans.sum { |p| p.candidates.length }}"
puts "  repository links re-pointed: #{plans.sum(&:usage_moved)}"
puts "  groups larger than a pair:   #{plans.count { |p| p.size > 2 }}"
puts "  cross-source merges:         #{plans.count { |p| p.candidates.any? { |c| c.source != p.destination.source } }}"
puts "  held (LC form not established): #{holds.count} groups, #{held_uris.count} records"
puts
puts '=== TIER 1 AFTER MERGES ==='
puts "  proposals in:                #{all_rows.count} + #{cleanup_rows.count} punctuation cleanup"
puts "  dropped (merged away):       #{all_rows.count { |r| victims.include?(r['uri']) }}"
puts "  dropped (held):              #{held_dropped}"
puts "  dropped (no longer exists):  #{gone}"
puts "  dropped (on hold list):      #{on_hold}"
puts "  dropped (already applied):   #{no_change}"
puts "  dropped (case-only no-op):   #{case_only}"
puts "  still to apply:              #{kept.count}"
puts
puts "Wrote #{MERGE_PLAN_PATH}"
puts "Wrote #{HELD_PATH}"
puts "Wrote #{TIER1_AFTER_PATH}"
puts "Process ended: #{Time.now}"
