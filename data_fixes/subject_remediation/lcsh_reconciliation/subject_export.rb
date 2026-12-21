# frozen_string_literal: true

require 'csv'
require 'json'
require_relative 'subject_normalizer'

# Loads a subject export into a uniform shape, so the rest of the pipeline does not
# care which export it came from.
#
# Two formats are supported:
#   * the stage 1 export (get_subjects_full.rb), which has a terms_json column
#   * the November 2023 export (reports/subject_remediation/subjects_test.csv),
#     whose terms column is Ruby Array#to_s, e.g. ["Genealogies. (genre_form)"]
#
# The legacy format is lossy -- it cannot distinguish a term that itself ends in a
# parenthesis, such as "Athens (Greece)" -- which is precisely why stage 1 emits JSON.
module SubjectExport
  TERM_TYPES = %w[
    topical geographic temporal genre_form uniform_title
    function occupation style_period cultural_context
  ].freeze

  Subject = Struct.new(:uri, :title, :source, :authority_id, :used, :terms, keyword_init: true) do
    # A heading is "stringy" when any term still has subdivision delimiters embedded
    # in it -- the EAD2002 legacy this project exists to fix.
    #
    # Not restricted to single-term records: 596 subjects have been partly split, so
    # they hold several terms of which one is still a run-on string, e.g.
    # ["Archaeological expeditions -- Mexico -- Chiapas.", "20th century"]. Testing
    # only terms.length == 1 reported those as tidy and undercounted the population by
    # 40%.
    def stringy?
      terms.any? { |t| t[:term].to_s.match?(SubjectNormalizer::DELIMITER_PATTERN) }
    end

    def unused? = used.nil? || used.empty?

    # The heading as a single normalized string, however it is currently stored.
    def heading
      segments.join('--')
    end

    # Each term is split on its own rather than joining them all and re-splitting.
    # Joining first corrupts open-ended chronological subdivisions: "1889-" followed
    # by "Sources" becomes "1889---Sources", and the `--+` delimiter pattern eats the
    # trailing hyphen, silently turning "1889-" into "1889". LCSH uses that open form
    # ("1889-" meaning 1889 to the present) throughout.
    def segments
      terms.flat_map { |t| SubjectNormalizer.segments(t[:term]) }
    end
  end

  class << self
    def load(path)
      csv = CSV.parse(File.read(path, encoding: 'bom|utf-8'), headers: true)
      json_format = csv.headers.include?('terms_json')
      csv.filter_map do |row|
        next if row['uri'].to_s.strip.empty?

        build_subject(row, json_format)
      end
    end

    private

    def build_subject(row, json_format)
      Subject.new(
        uri: row['uri'],
        title: row['title'].to_s,
        source: row['source'].to_s.strip,
        authority_id: row['authority_id'],
        used: parse_used(row['used']),
        terms: json_format ? parse_terms_json(row['terms_json']) : parse_terms_legacy(row['terms'])
      )
    end

    def parse_used(value)
      JSON.parse(value.to_s)
    rescue JSON::ParserError
      # Legacy exports wrote the Ruby array form: ["/repositories/5"]
      value.to_s.scan(%r{/repositories/\d+})
    end

    def parse_terms_json(value)
      Array(JSON.parse(value.to_s)).map do |term|
        { term: term['term'].to_s, term_type: term['term_type'].to_s }
      end
    rescue JSON::ParserError
      []
    end

    # ["Football players (topical)", "New Jersey (topical)"] -- match the type only
    # when it is one of the known enum values, so "Athens (Greece)" is left alone.
    def parse_terms_legacy(value)
      value.to_s.scan(/"((?:[^"\\]|\\.)*)"/).map do |match|
        text = match[0].gsub('\"', '"')
        if (m = text.match(/\A(.*) \((#{TERM_TYPES.join('|')})\)\z/m))
          { term: m[1], term_type: m[2] }
        else
          { term: text, term_type: nil }
        end
      end
    end
  end
end
