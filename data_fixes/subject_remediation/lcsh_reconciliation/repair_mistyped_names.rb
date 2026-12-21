# frozen_string_literal: true

# One-off repair: undo term_types this pipeline set to "geographic" on segments that
# are actually LCNAF NAMES rather than places.
#
# The bug: the LCNAF fallback in segment_resolver.rb hardcoded term_type "geographic"
# and marc_tag 151, on the assumption that a name-authority hit must be a place. LCNAF
# also holds personal names (100), corporate bodies (110), conferences (111) and
# uniform titles (130), so "Olympic Games (10th : 1932 : Los Angeles, Calif.)" and
# "Andrew W. Mellon Foundation" were written as geographic. A few are not names at all
# but loose label-endpoint matches against uniform titles -- "Notes" was a genre_form
# and became geographic.
#
# The resolver now reads the record's own 1XX tag, so this cannot recur, but 199
# records were already written on staging before the fix landed.
#
# The repair is deliberately narrow: for each affected record it restores ONLY the
# term_type of the offending term, taken from the pre-run snapshot, and leaves every
# other change from the run (splitting, period stripping, authority_id) in place.
#
#   bundle exec ruby repair_mistyped_names.rb                       # dry run
#   bundle exec ruby repair_mistyped_names.rb --apply
#
# BEFORE is the snapshot taken before the first write of the run.

require 'archivesspace/client'
require 'active_support/all'
require 'json'
require 'csv'
require_relative '../../../helper_methods.rb'
require_relative 'aspace_connection'
require_relative 'subject_normalizer'

# ---- Configuration ----
ENVIRONMENT = ASpaceConnection.environment # set LCSH_ENVIRONMENT=staging|production
BEFORE_PATH = Dir[File.join(__dir__, 'subjects_full_before_*.csv')].min
CURRENT_PATH = File.join(__dir__, 'subjects_full.csv')
CACHE_PATH = File.join(__dir__, 'authority_cache', 'lcnaf_cache.json')
# LcnafLookup.geographic? results: label key => whether LC holds it as a place.
PLACE_CACHE_PATH = File.join(__dir__, 'authority_cache', 'lcnaf_geographic_cache.json')
# Timestamped so a later pass never overwrites an earlier pass's record.
LOG_PATH = File.join(__dir__, "repair_mistyped_names_log_#{Time.now.strftime('%Y%m%d_%H%M%S')}.csv")
# 130 (uniform title) is excluded: those matches come from the label endpoint
# returning an unrelated title for a common word, so they are not evidence of
# anything. 100/110/111 are only trusted when LC returned the label we asked for.
NAME_TAGS = %w[100 110 111].freeze
# -----------------------

DRY_RUN = !ARGV.include?('--apply')

abort 'No pre-run snapshot (subjects_full_before_*.csv) found.' if BEFORE_PATH.nil?

@client = ASpaceConnection.connect(ENVIRONMENT)
puts(DRY_RUN ? 'DRY RUN -- nothing will be written. Pass --apply to repair.' : '*** APPLYING REPAIRS ***')
puts "Snapshot: #{File.basename(BEFORE_PATH)}"

cache = JSON.parse(File.read(CACHE_PATH, encoding: 'utf-8'))
name_keys = cache.select do |key, v|
  v.is_a?(Hash) && NAME_TAGS.include?(v['marc_tag']) &&
    SubjectNormalizer.match_key(v['label'].to_s) == key
end.keys.to_set
puts "#{name_keys.size} LCNAF segments are names rather than places"

# A bare town name is often also a personal name -- "Lawrence", "Clinton", "Irving" all
# match a 100 -- so a name hit alone is not evidence. After a place, as in
# "Kansas--Lawrence", the town is indirect geographic subdivision, and the resolver
# only typed it geographic once LC's place lookup confirmed it. The same evidence
# clears it here. The 2026-09-24 staging rerun flagged 18 such towns without this.
confirmed_places = if File.exist?(PLACE_CACHE_PATH)
                     JSON.parse(File.read(PLACE_CACHE_PATH, encoding: 'utf-8')).select { |_k, v| v == true }.keys.to_set
                   else
                     Set.new
                   end
puts "#{confirmed_places.size} segments confirmed as places by LC"

def terms_of(row)
  JSON.parse(row['terms_json'].to_s)
rescue JSON::ParserError
  []
end

before = {}
CSV.parse(File.read(BEFORE_PATH, encoding: 'bom|utf-8'), headers: true).each do |row|
  before[row['uri']] = terms_of(row)
end

# uri => { normalized term => term_type it should go back to }
repairs = {}
CSV.parse(File.read(CURRENT_PATH, encoding: 'bom|utf-8'), headers: true).each do |row|
  terms = terms_of(row)
  terms.each_with_index do |term, i|
    next unless term['term_type'] == 'geographic'

    key = SubjectNormalizer.match_key(term['term'])
    next unless name_keys.include?(key)
    next if i.positive? && terms[i - 1]['term_type'] == 'geographic' && confirmed_places.include?(key)

    # Exact match first. Failing that, the record was SPLIT by this pipeline, so the
    # snapshot holds one run-on term containing this segment -- its type is the one
    # the segment inherited. Matching only exactly missed 60 of 69 records.
    prior_terms = before[row['uri']] || []
    prior = prior_terms.find { |t| SubjectNormalizer.match_key(t['term'].to_s) == key } ||
            prior_terms.find { |t| SubjectNormalizer.match_key(t['term'].to_s).include?(key) }
    next if prior.nil? || prior['term_type'].to_s.empty?
    next if prior['term_type'] == 'geographic' # was already wrong before we touched it

    (repairs[row['uri']] ||= {})[key] = prior['term_type']
  end
end

puts "records to repair: #{repairs.count}"

log = CSV.open(LOG_PATH, 'w')
log << %w[uri before after status]

repaired = 0
repairs.each_with_index do |(uri, wanted), i|
  subject = @client.get(uri).parsed
  original = (subject['terms'] || []).map { |t| "#{t['term']} (#{t['term_type']})" }.join(' | ')

  changed = false
  subject['terms'] = (subject['terms'] || []).map do |term|
    target = wanted[SubjectNormalizer.match_key(term['term'])]
    if target && term['term_type'] != target
      changed = true
      term.merge('term_type' => target)
    else
      term
    end
  end

  unless changed
    log << [uri, original, nil, 'SKIPPED: already correct']
    next
  end

  after = subject['terms'].map { |t| "#{t['term']} (#{t['term_type']})" }.join(' | ')

  if DRY_RUN
    log << [uri, original, after, 'DRY RUN: would repair']
    puts "#{i + 1}/#{repairs.count} #{uri}\n    #{original}\n -> #{after}"
    next
  end

  post = @client.post(uri, subject)
  ok = post.status_code == 200 && !post.body.to_s.downcase.include?('error')
  log << [uri, original, after, ok ? 'repaired' : "ERROR: #{post.body}"]
  repaired += 1 if ok
  puts "#{i + 1}/#{repairs.count} #{uri} -> #{ok ? 'repaired' : "ERROR #{post.body.to_s[0, 120]}"}"
rescue StandardError => e
  log << [uri, nil, nil, "EXCEPTION: #{e.class}: #{e.message}"]
  puts "#{i + 1}/#{repairs.count} #{uri} -> EXCEPTION #{e.class}: #{e.message}"
ensure
  log.flush
end

log.close
puts(DRY_RUN ? 'Dry run complete; nothing was changed.' : "Repaired #{repaired} record(s).")
puts "Log written to #{LOG_PATH}"
