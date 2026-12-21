# frozen_string_literal: true

# Stage 2 of the LCSH reconciliation: build a local lookup index from the
# id.loc.gov bulk downloads and cache it as JSON.
#
# Download the sources first (about 233 MB, one time):
#
#   cd authority_cache
#   curl -LO https://id.loc.gov/download/authorities/subjects.madsrdf.nt.gz
#   curl -LO https://id.loc.gov/download/authorities/genreForms.madsrdf.nt.gz
#
# Offline and deterministic: no rate limits, and unlike the label API it also sees
# variant labels and superseded forms. Takes a couple of minutes over ~26M triples.
#
#   bundle exec ruby build_authority_index.rb [export.csv]

require 'json'
require_relative 'authority_index'
require_relative 'aat_index'
require_relative 'subject_export'
require_relative 'subject_normalizer'

CACHE_DIR = File.join(__dir__, 'authority_cache')
SOURCES = [
  File.join(CACHE_DIR, 'subjects.madsrdf.nt.gz'),
  File.join(CACHE_DIR, 'genreForms.madsrdf.nt.gz')
].freeze
INDEX_PATH = File.join(CACHE_DIR, 'authority_index.json')
AAT_INDEX_PATH = File.join(CACHE_DIR, 'aat_index.json')
AAT_SOURCES = {
  terms_path: File.join(CACHE_DIR, 'AATOut_2Terms.nt'),
  subjects_path: File.join(CACHE_DIR, 'AATOut_1Subjects.nt'),
  obsolete_path: File.join(CACHE_DIR, 'AATOut_ObsoleteSubjects.nt')
}.freeze

# Defaults to the November 2023 export so the pipeline is runnable without
# ArchivesSpace credentials; pass subjects_full.csv once stage 1 has run.
export_path = ARGV[0] || File.join(__dir__, '..', '..', '..', 'reports',
                                   'subject_remediation', 'subjects_test.csv')

missing = SOURCES.reject { |path| File.exist?(path) }
abort "Missing bulk download(s):\n  #{missing.join("\n  ")}\nSee the header of this file." if missing.any?

puts "Process started: #{Time.now}"
puts "Export: #{export_path}"

subjects = SubjectExport.load(export_path)
puts "#{subjects.count} subjects loaded"

# Every string we could possibly need to resolve: each heading as a whole (to detect
# established headings) and each of its segments (to type them individually).
targets = Set.new
subjects.each do |subject|
  targets << subject.heading
  subject.segments.each { |segment| SubjectNormalizer.candidates(segment).each { |c| targets << c } }
end
puts "#{targets.count} distinct strings to resolve"

index = AuthorityIndex.build(SOURCES, targets, progress: ->(msg) { puts "  #{msg} #{Time.now.strftime('%H:%M:%S')}" })
puts "#{index.count} of #{targets.count} strings matched an authority record"

serializable = index.transform_values do |entries|
  entries.map do |entry|
    record = entry[:record]
    {
      'uri' => record.uri,
      'label' => record.label,
      'marc_tag' => record.marc_tag,
      'term_type' => record.term_type,
      'subdivide_geo' => record.subdivide_geo,
      'deprecated' => record.deprecated,
      'relation' => entry[:relation]
    }
  end
end

File.write(INDEX_PATH, JSON.pretty_generate(serializable))
puts "Wrote #{INDEX_PATH} (#{(File.size(INDEX_PATH) / 1024.0 / 1024.0).round(1)} MB)"

# Getty AAT, if the dump has been unpacked. See aat_index.rb for where to get it.
if File.exist?(AAT_SOURCES[:terms_path])
  aat = AatIndex.build(**AAT_SOURCES, targets: targets,
                       progress: ->(msg) { puts "  aat #{msg}" })
  serializable_aat = aat.transform_values do |records|
    records.map do |record|
      { 'uri' => record.uri, 'label' => record.label, 'facet' => record.facet,
        'term_type' => record.term_type, 'relation' => record.relation }
    end
  end
  File.write(AAT_INDEX_PATH, JSON.pretty_generate(serializable_aat))
  puts "#{aat.count} of #{targets.count} strings matched an AAT concept"
  puts "Wrote #{AAT_INDEX_PATH}"
else
  puts "AAT dump not present; skipping (see aat_index.rb header)"
end
puts "Process ended: #{Time.now}"
