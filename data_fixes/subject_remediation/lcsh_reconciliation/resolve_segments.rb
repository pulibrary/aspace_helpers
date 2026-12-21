# frozen_string_literal: true

# Stage 3 of the LCSH reconciliation: normalize every heading, split it into
# segments, and resolve each distinct segment exactly once.
#
# The deduplication is what makes this tractable: 11,368 stringy headings contain
# 33,413 segment instances but only ~5,500 distinct segments, and the tail is short
# ("20th century" alone accounts for 3,116 of them).
#
# Read-only. Requires authority_cache/authority_index.json (stage 2).
#
#   bundle exec ruby resolve_segments.rb [export.csv]
#
# Pass --offline to skip the LCNAF network lookups and use only what is cached.

require 'csv'
require 'json'
require_relative 'lcnaf_lookup'
require_relative 'segment_resolver'
require_relative 'subject_export'
require_relative 'subject_normalizer'

CACHE_DIR = File.join(__dir__, 'authority_cache')
INDEX_PATH = File.join(CACHE_DIR, 'authority_index.json')
LCNAF_CACHE_PATH = File.join(CACHE_DIR, 'lcnaf_cache.json')
AAT_INDEX_PATH = File.join(CACHE_DIR, 'aat_index.json')
GEOGRAPHIC_CACHE_PATH = File.join(CACHE_DIR, 'lcnaf_geographic_cache.json')
DICTIONARY_PATH = File.join(__dir__, 'segment_dictionary.csv')

offline = ARGV.delete('--offline')
export_path = ARGV[0] || File.join(__dir__, '..', '..', '..', 'reports',
                                   'subject_remediation', 'subjects_test.csv')

abort "Missing #{INDEX_PATH}; run build_authority_index.rb first." unless File.exist?(INDEX_PATH)

puts "Process started: #{Time.now}"

index = JSON.parse(File.read(INDEX_PATH, encoding: 'utf-8'))
puts "#{index.count} indexed labels"

subjects = SubjectExport.load(export_path)
puts "#{subjects.count} subjects loaded"

# Distinct segments, with the position(s) they occur in and how often.
segments = Hash.new { |h, k| h[k] = { text: nil, count: 0, positions: [] } }
subjects.each do |subject|
  subject.segments.each_with_index do |segment, position|
    entry = segments[SubjectNormalizer.match_key(segment)]
    entry[:text] ||= segment
    entry[:count] += 1
    entry[:positions] << position
  end
end
puts "#{segments.count} distinct segments across #{segments.values.sum { |s| s[:count] }} instances"

# Anything LCSH/LCGFT could not place is a candidate for LCNAF -- overwhelmingly
# geographic names, which are not in the subjects scheme at all.
unmatched = segments.reject do |_key, entry|
  SubjectNormalizer.candidates(entry[:text]).any? { |c| index.key?(SubjectNormalizer.match_key(c)) }
end
puts "#{unmatched.count} segments unmatched in LCSH/LCGFT; checking LCNAF"

lcnaf = if offline
          cache = LcnafLookup::Cache.new(LCNAF_CACHE_PATH)
          puts "  --offline: using #{cache.size} cached LCNAF entries"
          unmatched.each_with_object({}) { |(key, _), out| out[key] = cache[key] if cache.key?(key) }
        else
          LcnafLookup.resolve_all(unmatched.values.map { |e| e[:text] },
                                  cache_path: LCNAF_CACHE_PATH,
                                  progress: ->(msg) { puts "  #{msg}" })
        end

# Corroborate placehood for everything still unresolved, so the classifier's
# indirect-geographic inference has evidence rather than a guess. Cached, so this
# only costs anything the first time a segment is seen.
unless offline
  still_unresolved = segments.reject do |key, entry|
    in_lcsh = SubjectNormalizer.candidates(entry[:text]).any? { |c| index.key?(SubjectNormalizer.match_key(c)) }
    hit = lcnaf[key]
    # A non-exact LCNAF hit is discarded by the resolver, so those segments are still
    # unresolved and need the placehood check like any other.
    exact = hit.is_a?(Hash) && SubjectNormalizer.match_key(hit['label'].to_s) == key
    # An exact hit on an AGENT tag is still worth checking: "Washington", "Girard" and
    # "Moi" all match personal names but are places here, and a confirmed place beats
    # a bare-word name match.
    agent_hit = exact && SegmentResolver::AGENT_TAGS.include?(hit['marc_tag'])
    in_lcsh || (exact && !agent_hit)
  end
  puts "#{still_unresolved.count} segments unresolved; checking which name places"
  LcnafLookup.confirm_geographic_all(still_unresolved.values.map { |e| e[:text] },
                                     cache_path: GEOGRAPHIC_CACHE_PATH,
                                     progress: ->(msg) { puts "  #{msg}" })
end

# Resolve each distinct segment once, at the earliest position it occupies. That is
# right for the dictionary but not for deciding what is ambiguous -- see the worksheet
# below.
resolutions = {}
segments.each do |key, entry|
  position = entry[:positions].min
  resolutions[key] = SegmentResolver.resolve(entry[:text], position, index: index, lcnaf: lcnaf)
end

CSV.open(DICTIONARY_PATH, 'w',
         write_headers: true,
         headers: %w[segment occurrences first_position term_type marc_tag origin
                     relation ambiguous candidates authorized_label needs_relabel
                     authority_uri]) do |csv|
  resolutions.sort_by { |key, _| -segments[key][:count] }.each do |key, res|
    csv << [
      res.segment, segments[key][:count], res.position, res.term_type, res.marc_tag,
      res.origin, res.relation, res.ambiguous, res.candidates, res.authorized_label,
      res.needs_relabel?, res.authority_uri
    ]
  end
end

def percent(part, whole)
  whole.zero? ? '0.0' : ((100.0 * part) / whole).round(1).to_s
end

# The worksheet a cataloguer actually fills in. Each row decided here releases every
# record that uses that segment, so this is where review effort belongs -- a few
# hundred decisions rather than several thousand record-by-record judgements.
#
# A segment is listed if it is ambiguous in ANY kind of position it occurs in. The
# resolver treats the main heading (position 0) and subdivisions (1+) differently, so
# testing only the earliest position hid segments that are unambiguous as a heading
# but ambiguous as a subdivision: "Biography" and "Exhibitions" were missing from the
# worksheet while holding 302 records in review on the 2026-10-09 production run.
DECISIONS_PATH = File.join(__dir__, 'segment_decisions_needed.csv')
EXISTING_DECISIONS_PATH = File.join(__dir__, 'segment_decisions.csv')
existing = {}
if File.exist?(EXISTING_DECISIONS_PATH)
  CSV.foreach(EXISTING_DECISIONS_PATH, headers: true, encoding: 'bom|utf-8') do |row|
    type = row['term_type'].to_s.strip
    existing[SubjectNormalizer.match_key(row['segment'].to_s)] = type unless type.empty?
  end
end

worksheet = segments.filter_map do |key, entry|
  main_uses = entry[:positions].count(&:zero?)
  sub_positions = entry[:positions].reject(&:zero?)
  probes = { 'main heading' => (0 if main_uses.positive?), 'subdivision' => sub_positions.min }.compact
  ambiguous_as = probes.select do |_label, position|
    SegmentResolver.resolve(entry[:text], position, index: index, lcnaf: lcnaf).ambiguous
  end
  next if ambiguous_as.empty?

  first = SegmentResolver.resolve(entry[:text], ambiguous_as.values.min, index: index, lcnaf: lcnaf)
  [key, entry, ambiguous_as.keys, first, main_uses, sub_positions.length]
end

CSV.open(DECISIONS_PATH, 'w', write_headers: true,
                              headers: %w[segment occurrences first_position ambiguous_as uses_as_main
                                          uses_as_subdivision suggested_type candidate_types
                                          existing_decision term_type]) do |csv|
  worksheet.sort_by { |_key, entry, *| -entry[:count] }.each do |key, entry, ambiguous_as, res, main_uses, sub_uses|
    entries = index[key] || []
    csv << [entry[:text], entry[:count], res.position, ambiguous_as.join(' + '), main_uses, sub_uses,
            res.term_type, entries.map { |e| "#{e['marc_tag']}:#{e['term_type']}" }.uniq.join(' '),
            existing[key],
            nil] # <- fill this in, then save as segment_decisions.csv
  end
end
undecided = worksheet.reject { |key, *| existing.key?(key) }
puts "Wrote #{DECISIONS_PATH} (#{worksheet.count} ambiguous segments, " \
     "#{worksheet.sum { |_key, entry, *| entry[:count] }} record-uses; " \
     "#{undecided.count} without a decision in #{File.basename(EXISTING_DECISIONS_PATH)})"

resolved = resolutions.values.count(&:resolved?)
total_instances = segments.values.sum { |s| s[:count] }
resolved_instances = resolutions.sum { |key, res| res.resolved? ? segments[key][:count] : 0 }

puts
puts '=== SEGMENT COVERAGE ==='
puts "  resolved: #{resolved} of #{resolutions.count} distinct (#{percent(resolved, resolutions.count)}%)"
puts "            #{resolved_instances} of #{total_instances} instances " \
     "(#{percent(resolved_instances, total_instances)}%)"
puts
puts '  by origin:'
resolutions.values.group_by(&:origin).sort_by { |_, v| -v.length }.each do |origin, list|
  puts "    #{origin.to_s.ljust(12)} #{list.length.to_s.rjust(5)} distinct"
end
puts
puts '  by term_type:'
resolutions.values.group_by(&:term_type).sort_by { |_, v| -v.length }.each do |type, list|
  puts "    #{(type || '(unresolved)').ljust(12)} #{list.length.to_s.rjust(5)} distinct"
end
puts
puts "  ambiguous (more than one term_type offered): #{resolutions.values.count(&:ambiguous)}"
puts "  needing relabel (variant or superseded form): #{resolutions.values.count(&:needs_relabel?)}"
puts
puts "Wrote #{DICTIONARY_PATH}"
puts "Process ended: #{Time.now}"
