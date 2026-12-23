# frozen_string_literal: true

# Finds subjects that become duplicates once the tier 1 normalizations are applied,
# and decides which record of each group should survive.
#
# Why this exists: normalization exposes latent duplicates. "Demography." and
# "Demography" have coexisted for years; strip the import-artifact period from the
# first and ArchivesSpace refuses the update with
#
#   {"error":{"terms":["Subject must be unique"],"conflicting_record":["/subjects/3605"]}}
#
# The right answer is not to force the update but to merge the pair, which re-points
# every linked record at the survivor and deletes the other.
#
# The key is CASE-INSENSITIVE because ArchivesSpace's uniqueness check runs on MySQL
# under a case-insensitive collation. That was confirmed the hard way: updating
# /subjects/10114 from "Tohono O'Odham Indians" to LC's "Tohono O'odham Indians"
# reported success but left the record pointing at the original /terms/9401 -- the
# Term lookup matched case-insensitively and reused the existing row. So a pair
# differing only in case is a duplicate to ArchivesSpace, and a case-only edit is
# not a change at all (see .case_only_change?).
#
# term_type is part of the key. "Cyanotypes" (topical, /subjects/10484) and
# "Cyanotypes." (genre_form, /subjects/205) are NOT duplicates -- they say different
# things, and ArchivesSpace lets both stand.
#
# source is NOT part of the key, because ArchivesSpace does not consider it: an lcsh
# "Diaries." normalized to "Diaries" collides with an aat "Diaries". It does decide
# which record survives -- see SOURCE_RANK -- and a merge that would fold another
# source into an LC record only goes ahead when LC actually establishes the heading.
# Otherwise the group is held for a cataloguer (see .resolve).
module DuplicateDetector
  # Survivor preference by source, lowest first. A cataloguing decision (2026-09-24):
  # LC vocabularies, then AAT, then the local genre lists, then anything unlisted, and
  # our own local headings last of all.
  SOURCE_RANK = { 'lcsh' => 0, 'lcnaf' => 0, 'aat' => 1, 'ftamc' => 2, 'gmgpc' => 2, 'local' => 4 }.freeze
  UNRANKED = 3
  LC_SOURCES = %w[lcsh lcnaf].freeze

  # One subject in its post-normalization state.
  #   terms:    what the record will hold after tier 1 is applied
  #   changed:  whether tier 1 proposes to change it (an unchanged record is the
  #             settled one and makes the better survivor)
  #   source:   the subject's source, which ranks survivors
  #   lc_valid: whether the classifier found the heading established by LC
  #             (established_heading or validly_constructed)
  Record = Struct.new(:uri, :terms, :usage, :authority_id, :changed, :source, :lc_valid,
                      keyword_init: true) do
    def id = uri.to_s[%r{/(\d+)\z}, 1].to_i
    def authority_id? = !authority_id.to_s.strip.empty?
    def display = terms.map { |t| "#{t[:term]} (#{t[:term_type]})" }.join(' | ')
    def source_rank = SOURCE_RANK.fetch(source.to_s.downcase, UNRANKED)
    def lc? = LC_SOURCES.include?(source.to_s.downcase)
  end

  Plan = Struct.new(:key, :destination, :candidates, keyword_init: true) do
    def size = candidates.length + 1
    def usage_moved = candidates.sum(&:usage)
  end

  # A group that collides across sources but may not be merged, because the LC record
  # that would survive is not a heading LC establishes. Its records stay distinct --
  # which means ArchivesSpace would refuse any update that completes the collision.
  Hold = Struct.new(:key, :records, keyword_init: true) do
    def display = records.first.display
  end

  module_function

  # Mirrors ArchivesSpace's uniqueness: the ordered list of (term, term_type),
  # compared case-insensitively, with surrounding whitespace ignored.
  def canonical_key(terms)
    terms.map { |t| [t[:term].to_s.strip.downcase, t[:term_type].to_s] }
  end

  # True when the only difference is capitalisation. ArchivesSpace cannot store such
  # a change -- the Term row is matched case-insensitively and reused -- so writing it
  # is a no-op that also leaves the derived `title` disagreeing with the term.
  def case_only_change?(current_terms, proposed_terms)
    return false if current_terms == proposed_terms

    canonical_key(current_terms) == canonical_key(proposed_terms)
  end

  # records: [Record]. Returns [Plan], one per group of two or more.
  def plans(records)
    resolve(records).first
  end

  # records: [Record]. Returns [plans, holds].
  #
  # A group whose best-ranked record is an LC record that LC does not establish may
  # not absorb other sources. It is split by source instead: each same-source subset
  # is still merged, and the group is reported as a Hold.
  def resolve(records)
    plans = []
    holds = []
    records.group_by { |record| canonical_key(record.terms) }.each do |key, group|
      next if group.length < 2

      if cross_source_blocked?(group)
        group.group_by { |r| r.source.to_s.downcase }.each_value do |same_source|
          plans << plan_for(key, same_source) if same_source.length > 1
        end
        holds << Hold.new(key: key, records: rank(group))
      else
        plans << plan_for(key, group)
      end
    end
    [plans.sort_by { |plan| -plan.size }, holds]
  end

  def cross_source_blocked?(group)
    return false if group.map { |r| r.source.to_s.downcase }.uniq.length < 2

    survivor = rank(group).first
    survivor.lc? && !survivor.lc_valid
  end

  def plan_for(key, group)
    ranked = rank(group)
    Plan.new(key: key, destination: ranked.first, candidates: ranked[1..])
  end

  # Which record survives. In priority order:
  #   1. the preferred source (SOURCE_RANK)
  #   2. one whose heading LC establishes
  #   3. one that does not need to change -- it is already in the target form,
  #      so keeping it means one fewer write and no risk of a failed update
  #   4. the most widely used, as the more established record
  #   5. one that already carries an authority_id
  #   6. the lowest id, i.e. the oldest, most likely to be referenced elsewhere
  def rank(group)
    group.sort_by do |record|
      [record.source_rank, record.lc_valid ? 0 : 1, record.changed ? 1 : 0, -record.usage,
       record.authority_id? ? 0 : 1, record.id]
    end
  end
end
