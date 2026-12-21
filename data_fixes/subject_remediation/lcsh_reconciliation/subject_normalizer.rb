# frozen_string_literal: true

require 'csv'

# Normalization for legacy ArchivesSpace subject headings imported from EAD2002.
#
# Our headings use a spaced delimiter (" -- ") and carry trailing periods, both of
# which are artifacts of the EAD/AT import. id.loc.gov matches labels strictly:
#
#   Illustrators--United States.    => 302 sh2001004474
#   Illustrators -- United States   => 404
#
# so nothing can be looked up until it has been through here.
#
# The trailing-period problem has no clean rule -- "Legal status, laws, etc." must
# keep its period while "United States." must lose it. Rather than guess, we emit
# an ordered list of candidate forms (see .candidates) and let the authority index
# decide which one actually matches. The abbreviation list below is only a
# preference hint, not a gate.
module SubjectNormalizer
  # Anything a cataloguer might have typed as a subdivision delimiter: double
  # hyphen, em dash, en dash, horizontal bar, figure dash or minus sign, with arbitrary
  # surrounding whitespace -- and a single hyphen with a space on BOTH sides, which LC
  # never uses inside a term ("Legislators - New Jersey - 20th century", 40 headings on
  # production 2026-10-09). Not with digits on BOTH sides, so "1861 - 1865" stays one range;
  # an unspaced hyphen ("Saint-Paul", "African-American") is never a delimiter.
  DELIMITER_PATTERN = /\s*(?:--+|[—–―‒−])\s*|(?<!\d)\s+-\s+|\s+-\s+(?!\d)/
  DELIMITER = '--'

  # Segments ending in one of these keep their period; it is part of the term.
  ABBREVIATIONS = %w[
    etc. Co. Inc. Ltd. Corp. Dept. Univ. Assn. Bros. Ave. Blvd.
    Jr. Sr. St. Ste. Mt. Ft. Is. Pt. Rev. Gen. Col. Capt. Lt. Sgt.
    Msgr. Prof. Dr. Mrs. Mme. Mlle.
  ].freeze

  # "Washington, D.C." / "U.S.A." -- two or more single-letter-plus-period runs.
  MULTI_DOT_ABBREVIATION = /\b(?:[[:alpha:]]\.){2,}\z/
  # "Smith, John A." -- a lone capital used as an initial.
  TRAILING_INITIAL = /\b[[:upper:]]\.\z/

  class << self
    # Full pipeline for a whole heading string, delimiters and all.
    # Returns the heading with canonical "--" delimiters and tidy whitespace.
    def normalize_heading(str)
      segments(str).join(DELIMITER)
    end

    # Split a heading into normalized segments. Empty segments (from stray
    # leading/trailing delimiters) are dropped.
    def segments(str)
      normalize_unicode(str)
        .split(DELIMITER_PATTERN)
        .map { |segment| correct(repair(normalize_whitespace(segment))) }
        .reject(&:empty?)
    end

    CORRECTIONS_PATH = File.join(__dir__, 'segment_corrections.csv')

    attr_writer :corrections

    def corrections
      @corrections ||= load_corrections(CORRECTIONS_PATH)
    end

    def load_corrections(path)
      return {} unless File.exist?(path)

      CSV.foreach(path, headers: true, encoding: 'bom|utf-8').to_h do |row|
        [match_key(row['from']), normalize_whitespace(row['to'])]
      end
    end

    def correct(segment)
      to = corrections[match_key(segment)]
      return segment unless to

      segment.end_with?('.') && !to.end_with?('.') ? "#{to}." : to
    end

    # Formatting slips that keep a segment from matching LC, found on production
    # 2026-10-09. Each is mechanical and cannot change what the segment says:
    #   "Children’s rights"     curly apostrophe -> the straight one LC uses
    #   "World War, 1939 -1945" spaces inside a date range closed up
    #   "19 century", "20thcentury", "20th. century" -> "19th century", "20th century"
    #   "-Philosophy"           a stray leading hyphen (not "-1800", an open date)
    #   "Civil War, 1936-1939," a stray trailing comma or semicolon
    #   "Berlin(Germany)"       a space before the parenthetical qualifier
    # Misspellings are NOT fixed here -- those need a person (segment corrections).
    CENTURY = /\A(\d{1,2})\s*(?:st|nd|rd|th)?\.?\s*century(\.?)\z/i

    def repair(segment)
      # Only the typographic quotes. The modifier letter apostrophe (U+02BC) is left
      # alone: ALA-LC romanization uses it, and LC's own heading is "Qurʼan".
      s = segment.tr("’‘", "'")
                 .gsub(/(?<=\d)\s*-\s*(?=\d)/, '-')
                 .sub(/\A-+\s*(?=\D)/, '')
                 .sub(/\s*[,;]+\z/, '')
                 .gsub(/(?<=[[:alpha:]])\(/, ' (')
      if (m = s.match(CENTURY))
        s = "#{ordinal(m[1].to_i)} century#{m[2]}"
      end
      s
    end

    def ordinal(n)
      suffix = (11..13).cover?(n % 100) ? 'th' : { 1 => 'st', 2 => 'nd', 3 => 'rd' }.fetch(n % 10, 'th')
      "#{n}#{suffix}"
    end

    def normalize_unicode(str)
      str.to_s.unicode_normalize(:nfc)
    end

    def normalize_whitespace(str)
      str.to_s.gsub(/[[:space:]]+/, ' ').strip
    end

    # True when a trailing period belongs to the term rather than to the
    # import artifact.
    def abbreviation?(segment)
      text = normalize_whitespace(segment)
      return false unless text.end_with?('.')

      return true if ABBREVIATIONS.any? { |abbr| text.end_with?(" #{abbr}") || text == abbr }
      return true if text.match?(MULTI_DOT_ABBREVIATION)
      return true if text.match?(TRAILING_INITIAL)

      false
    end

    def strip_trailing_period(segment)
      text = normalize_whitespace(segment)
      text.end_with?('.') ? text.sub(/\.\z/, '').rstrip : text
    end

    # Punctuation-only cleanup of one stored term, for records the pipeline does not
    # otherwise rewrite (tiers 2 and 3). Canonical delimiters, tidy whitespace, and
    # trailing periods stripped -- repeatedly, since "Letters.." occurs -- unless the
    # period belongs to an abbreviation. Never splits the term or changes its words,
    # so the heading says exactly what it said before.
    def tidy_term(term)
      segments(term).map do |segment|
        segment = strip_trailing_period(segment) while segment.end_with?('.') && !abbreviation?(segment)
        segment
      end.reject(&:empty?).join(DELIMITER)
    end

    # Ordered candidate forms to try against the authority index, most likely
    # first. The index picks the one that matches; we never have to be right
    # about the period on our own.
    def candidates(segment)
      text = normalize_whitespace(segment)
      forms = if !text.end_with?('.')
                [text]
              elsif abbreviation?(segment)
                [text, strip_trailing_period(text)]
              else
                [strip_trailing_period(text), text]
              end
      forms.reject(&:empty?).uniq
    end

    # Case- and punctuation-insensitive key for index lookup, so that
    # "United States." and "united states" collapse to the same bucket.
    def match_key(str)
      normalize_whitespace(normalize_unicode(str))
        .downcase
        .sub(/\.\z/, '')
        .gsub(/[[:space:]]+/, ' ')
    end
  end
end
