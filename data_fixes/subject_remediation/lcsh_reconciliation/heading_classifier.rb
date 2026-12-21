# frozen_string_literal: true

require_relative 'segment_resolver'
require_relative 'subject_normalizer'

# Turns a subject record into a proposed terms array plus a verdict about how safe
# it is to apply.
#
# A deliberate separation runs through this file: **tier 1 changes structure, never
# vocabulary.** Splitting "Libraries -- United States -- History" into three
# correctly typed terms does not alter what the heading says, so it is safe to
# automate. Replacing "Illegal aliens" with "Noncitizens" does alter what it says --
# that is a cataloguing decision, and it goes to the report for a human, however
# unambiguous LC's own mapping may be.
#
# The other thing worth stating plainly: a heading that does not resolve as a whole
# string is *not* thereby invalid. LCSH is a synthetic vocabulary -- a main term plus
# free-floating subdivisions is valid whether or not LC ever established that exact
# combination. "Football players--New Jersey--Princeton" 404s at id.loc.gov and is
# perfectly good practice. Validity is judged per segment, not per string.
module HeadingClassifier
  TIER_AUTO = 'tier1_auto'
  TIER_REVIEW = 'tier2_review'
  TIER_REPORT = 'tier3_report'
  TIER_NO_CHANGE = 'no_change'

  # Thesauri other than LC's. A term from one of them is that vocabulary's own term, so
  # LC's rules and see-references are not held against it (decisions 2026-10-09: AAT;
  # ICPSR once `icpsr` became an allowed subject source; RBMS genre terms, `rbgenr`).
  # `local` is deliberately not on this list.
  NON_LC_THESAURI = %w[aat icpsr rbgenr].freeze
  NON_LC_CATEGORY = 'non_lc_thesaurus_term'

  Verdict = Struct.new(
    :subject, :tier, :category, :notes, :proposed_terms, :current_terms,
    :resolutions, :established_uri, :authority_id,
    keyword_init: true
  ) do
    def changed?
      proposed_terms != current_terms
    end

    def proposed_display
      proposed_terms.map { |t| "#{t[:term]} (#{t[:term_type]})" }.join(' | ')
    end

    def current_display
      current_terms.map { |t| "#{t[:term]} (#{t[:term_type]})" }.join(' | ')
    end
  end

  class << self
    def classify(subject, index:, lcnaf: {}, decisions: {}, geographic_names: {}, aat: {}, not_agents: Set.new)
      resolutions = resolve_segments(subject, index, lcnaf, decisions, geographic_names, aat, not_agents)
      keep_main_term_type(subject, resolutions)
      infer_indirect_geographic(resolutions, geographic_names)
      established = established_record(subject, index)
      tier, category, notes = verdict_for(resolutions, established, subject.source)

      verdict = Verdict.new(
        subject: subject, tier: tier, category: category, notes: notes,
        proposed_terms: resolutions.map { |r| { term: r.preferred_term, term_type: r.term_type } },
        current_terms: subject.terms.map { |t| { term: t[:term].to_s, term_type: t[:term_type] } },
        resolutions: resolutions,
        established_uri: established&.dig('uri'),
        authority_id: established&.dig('uri') || subject.authority_id
      )

      # Nothing to do is its own outcome, and a large one: many records were already
      # split correctly by the earlier remediation rounds.
      verdict.tier = TIER_NO_CHANGE if tier == TIER_AUTO && !verdict.changed?
      # Left exactly as it is: nothing proposed, so nothing can ever be written.
      verdict.proposed_terms = verdict.current_terms if category == NON_LC_CATEGORY
      verdict
    end

    # A source value that disagrees with where the heading actually resolved. Not a
    # tier on its own -- reported alongside whatever else the record needs.
    def source_mismatch(verdict)
      return nil if verdict.resolutions.empty?

      origins = verdict.resolutions.map(&:origin).uniq
      declared = verdict.subject.source.to_s.downcase
      return nil if declared.empty?

      resolved_in_lc = origins.include?('lcsh') || origins.include?('lcnaf')
      return 'declared non-LC source but resolves in LCSH/LCNAF' if resolved_in_lc && !%w[lcsh lcnaf
                                                                                          naf].include?(declared)

      nil
    end

    private

    def resolve_segments(subject, index, lcnaf, decisions = {}, geographic_names = {}, aat = {}, not_agents = Set.new)
      # The existing types are only a hint, and only meaningful when the record was
      # already split: for a stringy heading every segment sits inside one term, so
      # that term's type says nothing about the segments after the first.
      existing_types = subject.stringy? ? [] : subject.terms.map { |t| t[:term_type] }
      resolutions = subject.segments.each_with_index.map do |segment, position|
        SegmentResolver.resolve(segment, position, index: index, lcnaf: lcnaf,
                                                   prefer_type: existing_types[position],
                                                   decisions: decisions,
                                                   geographic_names: geographic_names, aat: aat,
                                                   not_agents: not_agents)
      end
    end

    # An AAT record's genre term stays a genre term. The resolver looks words up in LC
    # first, and where LC holds one only as a 150 topic it types it topical -- which on
    # 2026-10-09 retyped 332 AAT genre terms ("Photogravures", "Cabinet photographs").
    # The record's source says which vocabulary the term comes from; LC's lack of a
    # genre/form heading for the word does not make the AAT term a topic. Main term
    # only: the record's existing type describes the main term, not its subdivisions.
    #
    # The same holds for occupation, for every source: LC has no occupation type, so
    # its 150 for "Architects" says nothing against the record's occupation type --
    # which ArchivesSpace exports as MARC 656 / EAD <occupation>. The same day retyped
    # 457 occupation terms topical before this was in place.
    def keep_main_term_type(subject, resolutions)
      main = resolutions.first
      return unless main && main.term_type == 'topical'

      current = subject.terms.first&.dig(:term_type)
      keep = (current == 'occupation') ||
             (current == 'genre_form' && NON_LC_THESAURI.include?(subject.source.to_s.downcase))
      return unless keep

      main.term_type = current
      main.ambiguous = false
    end

    # LCSH subdivides place indirectly: the larger jurisdiction first, then the local
    # place unqualified -- $z New Jersey $z Princeton. The standalone name authority
    # is "Princeton (N.J.)", so the bare local form has no record of its own and
    # cannot resolve on its own terms. It is still correct practice, and "Princeton"
    # alone accounts for 496 uses in our data.
    #
    # So an unresolved segment directly following a geographic one is read as the
    # second half of an indirect subdivision -- but only when LCNAF corroborates that
    # the bare string names a place (see LcnafLookup.geographic?).
    #
    # Corroboration matters. Applied blindly this rule typed "Election" (35 uses),
    # "Board of Education" and the typo "Adminisitration" as places purely because a
    # place happened to precede them. Confirmed segments are treated as settled and
    # reach tier 1; unconfirmed ones stay unresolved and are reported, which is the
    # honest answer -- we could not establish what they are.
    def infer_indirect_geographic(resolutions, geographic_names = {})
      resolutions.each_with_index do |res, position|
        next if position.zero? || res.resolved?

        previous = resolutions[position - 1]
        next unless previous.term_type == 'geographic'
        next if res.segment.to_s.match?(/\d/) # a date is not a place
        next unless geographic_names[SubjectNormalizer.match_key(res.segment)]

        res.term_type = 'geographic'
        res.origin = 'indirect_geo'
        res.ambiguous = false
      end
      resolutions
    end

    # Returns [tier, category, notes]. Anything that must not be written lands in the
    # report; anything a human should choose between lands in review; the rest is
    # a safe structural split.
    def verdict_for(resolutions, established, source = nil)
      report_verdict(resolutions, source) ||
        review_verdict(resolutions, source) ||
        [TIER_AUTO, established ? 'established_heading' : 'validly_constructed', []]
    end

    def report_verdict(resolutions, source = nil)
      # Only the MAIN term decides this. A name matching further along the heading says
      # nothing about what the heading is: "Geologists--New York (State)--Clinton" was
      # flagged because a person is called Clinton, and "College students--Kentucky--
      # Augusta" because someone is called Augusta. Those are places in an indirect
      # subdivision, not agents. Scoping to position 0 dropped 83 such verdicts.
      #
      # Checked before "unresolved": a name-authority match carries no term_type, so it
      # would otherwise be reported as unmatchable when we know exactly what it is.
      # Only the MAIN term decides this, and only when the resolver judged it a real
      # agent -- see SegmentResolver, which weighs the authority file it came from, the
      # MARC tag, NameTitle status and the heading's qualifier.
      main = resolutions.first
      return nil if main&.agent_uncertain # a person must decide -- see #review_verdict
      if main&.agent
        return [TIER_REPORT, 'should_be_agent', ["name authority as main term: #{main.segment}"]]
      end

      unresolved = resolutions.reject(&:resolved?)
      if unresolved.any?
        # An AAT or ICPSR term LC does not hold is that thesaurus's own term, not an
        # error. It cannot be split or typed from LC either, so the record is left as
        # it is -- counted, not reported (decision 2026-10-09). See #classify.
        if NON_LC_THESAURI.include?(source.to_s.downcase)
          return [TIER_NO_CHANGE, NON_LC_CATEGORY, ["not in LC, left as is: #{join(unresolved)}"]]
        end

        return [TIER_REPORT, 'unmatchable_segment', ["unresolved: #{join(unresolved)}"]]
      end

      relabels = resolutions.select(&:needs_relabel?)
      # LC's see-references do not apply to an AAT term: "Scrapbooks" is AAT's own
      # preferred term though LC lists it under "Albums (Books)". Main heading only --
      # a subdivision match also supplies the type, and is often a coincidence
      # ("Orange" -> "Oranges"), so those are still reported. Decision 2026-10-09.
      relabels = relabels.reject { |r| r.position.zero? } if NON_LC_THESAURI.include?(source.to_s.downcase)
      return nil if relabels.empty?

      category = relabels.any? { |r| r.relation == 'earlier' } ? 'superseded_form' : 'variant_form'
      [TIER_REPORT, category, relabels.map { |r| "#{r.segment} -> #{r.authorized_label} (#{r.relation})" }]
    end

    def review_verdict(resolutions, source = nil)
      main = resolutions.first
      if main&.agent_uncertain
        return [TIER_REVIEW, 'possible_agent',
                ["LCNAF has only a bare personal name \"#{main.authorized_label}\" -- a person, or a subject?"]]
      end

      ambiguous = resolutions.select(&:ambiguous)
      return [TIER_REVIEW, 'ambiguous_term_type', ["ambiguous: #{join(ambiguous)}"]] if ambiguous.any?

      # SubdivideGeographically is an LCSH rule. An AAT genre term followed by a place
      # ("Diplomatic documents--China") is not held to it -- decision 2026-10-09.
      return nil if NON_LC_THESAURI.include?(source.to_s.downcase)

      problem = geographic_subdivision_problem(resolutions)
      problem ? [TIER_REVIEW, 'geographic_subdivision_not_permitted', [problem]] : nil
    end

    def join(resolutions)
      resolutions.map(&:segment).join(' | ')
    end

    def established_record(subject, index)
      entries = index[SubjectNormalizer.match_key(subject.heading)]
      return nil unless entries

      entries.find { |e| e['relation'] == 'authorized' }
    end

    # LC records whether a heading may be subdivided by place. A geographic
    # subdivision under a main term that forbids it is a genuine construction error.
    #
    # The test applies to TOPICAL main terms (150) only. `SubdivideGeographically`
    # governs whether a topic may take a place subdivision; it says nothing about a
    # heading whose main term is itself a place. "China--Foreign relations--Japan" and
    # "United States--Foreign relations--Austria" are textbook LCSH, and checking the
    # flag against a 151 main term flagged 213 such records as errors -- the right
    # data applied to the wrong case.
    def geographic_subdivision_problem(resolutions)
      main = resolutions.first
      return nil unless main&.resolved?
      return nil unless main.marc_tag == '150'
      return nil if main.subdivide_geo

      geo = resolutions[1..].to_a.select { |r| r.term_type == 'geographic' }
      return nil if geo.empty?

      "#{main.segment} is not marked SubdivideGeographically but carries #{geo.map(&:segment).join(', ')}"
    end
  end
end
