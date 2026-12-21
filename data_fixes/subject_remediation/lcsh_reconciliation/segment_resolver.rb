# frozen_string_literal: true

require_relative 'subject_normalizer'

# Decides what a single segment of a heading is, given every authority record whose
# label matches it.
#
# Ambiguity is the norm rather than the exception -- in our data "Diaries",
# "Sources", "History", "Correspondence" and "Photographs" each match both a 150
# topical heading record and an 18X subdivision record:
#
#   Sources  sh2002012007  185  form subdivision    $v  genre_form
#   Sources  sh2002012010  180  general subdivision $x  topical
#
# Position is what disambiguates. The first segment of a heading is a main term and
# should match a heading record (1XX); everything after it is a subdivision and
# should match a subdivision record (18X). Geographic names are the exception: they
# are established as 151 headings in LCNAF and used as $z, so a 151 in a later
# position is correct, not an error.
module SegmentResolver
  HEADING_TAGS = %w[150 151 155].freeze
  # Order is significant: #choose walks these in sequence. Terms such as "Sources",
  # "Correspondence" and "Diaries" are established as BOTH a form subdivision (185,
  # $v) and a general one (180, $x). For archival description the form subdivision is
  # nearly always what is meant -- it describes what the material is -- and $x is
  # definitionally the residual category, so the specific tags come first. Any term
  # offering both is flagged ambiguous regardless, so a human still confirms.
  SUBDIVISION_TAGS = %w[185 182 181 180].freeze
  # 130 (uniform title) is deliberately absent. Uniform titles collide with ordinary
  # English -- the label endpoint returned titles for "Notes", "Theoretical physics"
  # and "Chiapas" -- so a 130 hit is not evidence of a name and the segment is better
  # left unresolved.
  NAME_TAGS = %w[100 110 111].freeze
  UNIFORM_TITLE_TAG = '130'

  # Which name tags actually denote an AGENT. Conference names (111) are events --
  # "Congress of Vienna (1814-1815)", "Louisiana Purchase Exposition (1904 : Saint
  # Louis, Mo.)" -- and Princeton keeps those as subjects, so they are typed and
  # applied like any other heading rather than flagged for conversion.
  AGENT_TAGS = %w[100 110].freeze

  # Parenthetical qualifiers LC uses for things that take name-heading form but are
  # not agents: fictional and legendary figures, deities, vessels, and buildings.
  # "Faust (Legendary character)", "Delaware (Ship)", "Daphni (Monastery)".
  # NB: written without /x -- in extended mode Ruby strips the spaces INSIDE the
  # alternatives, so "Legendary character" silently became "Legendarycharacter" and
  # matched nothing.
  NON_AGENT_QUALIFIER = Regexp.new(
    format('\\((?:%s)\\)', [
      'Legendary character', 'Fictitious character', 'Mythical character',
      '(?:Greek|Roman|Norse|Egyptian|Hindu|Celtic) deity', 'Biblical figure', 'Spirit',
      'Ship', 'Sloop', 'Frigate', 'Steamboat', 'Submarine', 'Aircraft carrier',
      'Schooner', 'Brig', 'Monastery', 'Church', 'Cathedral', 'Mosque', 'Temple',
      'Castle', 'Palace', 'Fort'
    ].join('|')), Regexp::IGNORECASE
  )

  # Only the tags that map to an ArchivesSpace term_type; name tags deliberately have
  # no entry, so a name-authority match is not treated as a resolved subject term.
  TERM_TYPE_BY_TAG = { '150' => 'topical', '151' => 'geographic', '155' => 'genre_form',
                       '180' => 'topical', '181' => 'geographic', '182' => 'temporal',
                       '185' => 'genre_form' }.freeze

  # Chronological subdivisions LC never established individually -- "1941-1944",
  # "To 1500". Only used when nothing in the authority file matched.
  CHRONOLOGICAL_PATTERN = /\A(?:\d{1,4}(?:-\d{0,4})?|(?:To|Since)\s+\d{1,4}|\d{1,2}(?:st|nd|rd|th)\s+century)\.?\z/i

  # Named periods ending in a date -- "Civil War, 1861-1865", "Colonial period, ca.
  # 1600-1775", "17th-18th centuries". LC establishes most only under particular
  # headings, so the authority file alone cannot confirm them; after the main heading
  # they are chronological subdivisions ($y). Decision 2026-10-09: type them temporal
  # in subdivision position. A year is 3-4 digits, so "Apollo 11" is not a date.
  NAMED_PERIOD_PATTERN = /(?:\b\d{3,4}(?:\s*-\s*\d{0,4})?|\b\d{1,2}(?:st|nd|rd|th)(?:\s*-\s*\d{1,2}(?:st|nd|rd|th))?[\s-]+centur(?:y|ies))\.?\z/i

  Resolution = Struct.new(
    :segment, :position, :term_type, :marc_tag, :authority_uri, :authorized_label,
    :relation, :origin, :ambiguous, :candidates, :subdivide_geo, :deprecated, :name_title,
    :agent, :agent_uncertain, keyword_init: true
  ) do
    def resolved? = !term_type.nil?

    # The string to write into the term.
    #
    # On an exact match against LC's current authorized label we adopt LC's form.
    # That is not a vocabulary change -- it is the same heading -- but it does fix
    # the two import artifacts in one move: the trailing period ("Princeton.") and
    # the shouted forms the AT import left behind ("UNITED STATES", 2,036 uses).
    #
    # On a variant or superseded match we deliberately keep our own form. Adopting
    # the authorized label there WOULD change what the heading says, which is a
    # cataloguing decision and belongs in the tier 3 report, not in an automated run.
    def preferred_term
      if relation == 'authorized' && !authorized_label.to_s.empty?
        authorized_label
      else
        SubjectNormalizer.candidates(segment).first
      end
    end

    # True when the authorized form differs from what we have -- a see-reference or
    # a heading LC has since changed.
    def needs_relabel?
      resolved? && authorized_label && !authorized_label.empty? &&
        SubjectNormalizer.match_key(authorized_label) != SubjectNormalizer.match_key(segment)
    end
  end

  class << self
    # index: the hash written by build_authority_index.rb
    # lcnaf: { match_key => {'uri'=>, 'label'=>} | nil }, may be empty
    # prefer_type: the term_type the record already carries. Used only to break a
    #   tie between otherwise equally valid records -- see #choose.
    # decisions: { match_key => term_type }, a cataloguer's standing answer for a
    #   segment that is genuinely ambiguous. Ambiguity is a property of the SEGMENT,
    #   not of the record: 273 undecided segments were putting 4,808 records into
    #   review. Deciding "Sources as a subdivision means $v" once releases all 1,470
    #   records that use it.
    # not_agents: match keys a cataloguer has ruled are subjects, not agents, though
    #   LCNAF holds a name for them (not_agents.csv -- Kashmir, Hare Krishna).
    def resolve(segment, position, index:, lcnaf: {}, prefer_type: nil, decisions: {},
                geographic_names: {}, aat: {}, not_agents: Set.new)
      entries = lookup(segment, index)

      if entries.any?
        decided = decisions[SubjectNormalizer.match_key(segment)]
        # A decision is stored per segment but made about one kind of position. Honour
        # it only where LC has a record of that type valid for this slot; otherwise a
        # genre_form decision about "--Exhibitions" borrows the 185 subdivision record
        # and retypes a standalone "Exhibitions" heading, which LC holds only as 150.
        decided = nil if decided && positional_entries(entries, position).none? { |e| e['term_type'] == decided }
        chosen = choose(entries, position, decided || prefer_type)
        resolution = build(segment, position, chosen, entries, 'lcsh', prefer_type)
        resolution.ambiguous = false if decided && chosen['term_type'] == decided
        return resolution
      end

      # A confirmed place beats a name-authority match on the same string. "Washington"
      # and "Girard" both match personal names, but in our data they are places -- and
      # a bare common word is weak evidence of a person.
      place = geographic_names[SubjectNormalizer.match_key(segment)]

      if (name = lcnaf[SubjectNormalizer.match_key(segment)]) && exact_match?(name, segment) &&
         name['marc_tag'] != UNIFORM_TITLE_TAG && !(place && NAME_TAGS.include?(name['marc_tag']))
        # LCNAF is not only places -- it holds personal, corporate and conference
        # names too. Take the type from the record's own 1XX tag rather than assuming
        # 151; assuming it typed "Atwood, Margaret, 1939-" as geographic. A name tag
        # leaves term_type nil, which routes the record to should_be_agent.
        tag = name['marc_tag'] || '151'
        # Whether this is really an agent, decided here where the evidence is rather
        # than re-derived by the classifier. A conference, a work, a legendary
        # character or a ship all take name-heading form but are subjects.
        agent = AGENT_TAGS.include?(tag) && !name['name_title'] &&
                !NON_AGENT_QUALIFIER.match?(segment.to_s) &&
                !not_agents.include?(SubjectNormalizer.match_key(segment))
        # A bare personal name -- no comma, dates or qualifier, i.e. LCNAF 100 0 $a only --
        # is weak evidence of a person: "Kashmir" and "Hare Krishna" both match one, and
        # were wrongly converted on 2026-10-09 (Socrates matches the same way and is
        # right). Such matches go to a person to decide; see HeadingClassifier.
        uncertain = agent && tag == '100' && !name['label'].to_s.match?(/[,(\d]/)
        # Agents deliberately get no term_type -- that is what routes them to
        # should_be_agent. Everything else is a subject, so it gets one.
        type = TERM_TYPE_BY_TAG[tag]
        type ||= (prefer_type || 'topical') unless agent
        return Resolution.new(
          segment: segment, position: position,
          term_type: type, marc_tag: tag, agent: agent, agent_uncertain: uncertain,
          authority_uri: name['uri'], authorized_label: name['label'],
          relation: 'authorized', origin: 'lcnaf', ambiguous: false, candidates: 1,
          name_title: name['name_title'] ? true : false
        )
      end

      # Getty AAT, tried after LCSH and LCNAF. It carries the document-type vocabulary
      # LCSH lacks -- "estate records", "lecture notes", "letterpress copybooks" -- and
      # its facet decides the term_type: only the Objects facet is genre/form.
      if (aat_records = aat[SubjectNormalizer.match_key(segment)]) && !aat_records.empty?
        record = aat_records.first
        type = record['term_type'] || prefer_type || 'topical'
        return Resolution.new(
          segment: segment, position: position,
          term_type: type, marc_tag: nil,
          authority_uri: record['uri'], authorized_label: record['label'],
          relation: record['relation'] == 'preferred' ? 'authorized' : 'variant',
          origin: 'aat', ambiguous: false, candidates: aat_records.length
        )
      end

      if CHRONOLOGICAL_PATTERN.match?(segment.to_s.strip)
        return Resolution.new(
          segment: segment, position: position,
          term_type: 'temporal', marc_tag: nil,
          authority_uri: nil, authorized_label: nil,
          relation: nil, origin: 'pattern', ambiguous: false, candidates: 0
        )
      end

      if position.positive? && NAMED_PERIOD_PATTERN.match?(segment.to_s.strip)
        return Resolution.new(
          segment: segment, position: position,
          term_type: 'temporal', marc_tag: nil,
          authority_uri: nil, authorized_label: nil,
          relation: nil, origin: 'period_pattern', ambiguous: false, candidates: 0
        )
      end

      Resolution.new(segment: segment, position: position, origin: 'unresolved',
                     ambiguous: false, candidates: 0)
    end

    private

    # The label endpoint also matches variant labels, and where several concepts share
    # a label it returns whichever it finds first. Asking it for "Chiapas" -- a Mexican
    # state -- comes back with "Creación literaria (Tuxtla Gutiérrez, Mexico)", a
    # uniform title. Treating those as real matches produced 185 spurious
    # should_be_agent verdicts, so a hit only counts when the label LC returns is the
    # one we asked for. Anything else is noise and the segment stays unresolved, where
    # the indirect-geographic corroboration can still reach it.
    # A name-form heading that is nonetheless a subject: either LC filed it under
    # subjects (named structures), or it is a conference/event we keep as a subject.
    def subject_shaped_name?(tag)
      NAME_TAGS.include?(tag)
    end

    def exact_match?(name, segment)
      SubjectNormalizer.match_key(name['label'].to_s) == SubjectNormalizer.match_key(segment)
    end

    # Try each candidate form of the segment (with and without a trailing period).
    def lookup(segment, index)
      SubjectNormalizer.candidates(segment).each do |candidate|
        entries = index[SubjectNormalizer.match_key(candidate)]
        return entries if entries && !entries.empty?
      end
      []
    end

    def choose(entries, position, prefer_type = nil)
      order = tag_order(position)

      # If the record already carries a term_type and a tag valid for this position
      # agrees with it, keep it. Without this, a genre_form subject like
      # "Photographs." would be retyped topical purely because 150 outranks 155 in
      # the default order -- churn, and wrong for the AAT-sourced genre terms.
      kept = prefer_type && entries.find { |e| e['term_type'] == prefer_type && order.include?(e['marc_tag']) }
      return kept if kept

      by_tag = order.lazy.filter_map { |tag| entries.find { |e| e['marc_tag'] == tag } }.first
      by_tag || entries.first
    end

    # Candidates whose tag class matches the slot: heading records for a main term,
    # subdivision records (plus 151, a valid $z) for a subdivision.
    def positional_entries(entries, position)
      valid = position.zero? ? HEADING_TAGS + NAME_TAGS : SUBDIVISION_TAGS + ['151']
      in_class = entries.select { |e| valid.include?(e['marc_tag']) }
      in_class.empty? ? entries : in_class
    end

    def ambiguous?(entries, position)
      positional_entries(entries, position).filter_map { |e| e['term_type'] }.uniq.length > 1
    end

    # A main term should be a heading record; a subdivision should be a subdivision
    # record. In a later position a geographic name (151) is a legitimate $z, and
    # after that any heading record beats nothing.
    def tag_order(position)
      if position.zero?
        HEADING_TAGS + NAME_TAGS + SUBDIVISION_TAGS
      else
        SUBDIVISION_TAGS + ['151'] + HEADING_TAGS + NAME_TAGS
      end
    end

    def build(segment, position, chosen, entries, origin, prefer_type = nil)
      # A heading established in the LCSH subjects file is a subject, whatever form its
      # heading takes. Named structures -- "Parthenon (Athens, Greece)", "Nassau Hall
      # (Princeton, N.J.)" -- carry a 110 corporate tag because that is the form of the
      # heading, but LC put them in the subject authority file. Leaving term_type nil
      # made them look unresolved and flagged them as agents.
      type = chosen['term_type']
      type ||= (prefer_type || 'topical') if subject_shaped_name?(chosen['marc_tag'])
      Resolution.new(
        segment: segment,
        position: position,
        term_type: type,
        marc_tag: chosen['marc_tag'],
        authority_uri: chosen['uri'],
        authorized_label: chosen['label'],
        relation: chosen['relation'],
        origin: origin,
        # Ambiguous only when the candidates that are *valid for this position* still
        # disagree. "20th century" also matches a 150 topical heading ("Twentieth
        # century"), but in a subdivision slot only the 182 record applies, so there
        # is nothing for a human to decide. Judging over every candidate regardless
        # of position flagged a third of the corpus for review, most of it spurious.
        ambiguous: ambiguous?(entries, position),
        candidates: entries.length,
        subdivide_geo: chosen['subdivide_geo'] || false,
        deprecated: chosen['deprecated'] || false
      )
    end
  end
end
