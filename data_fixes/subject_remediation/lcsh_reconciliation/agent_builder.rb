# frozen_string_literal: true

require_relative 'subject_normalizer'

# Builds ArchivesSpace agent records from an LCNAF heading.
#
# The componentisation comes from the record's MARC key rather than from splitting
# the display string, because the subfield codes already say what each part is:
#
#   1001 $aAtwood, Margaret,$d1939-
#   1001 $aBowie, Robert R.$q(Robert Richardson),$d1909-2013
#   1101 $aUnited States.$bArmy.$bInfantry Division, 4th
#
# $a primary, $q fuller form, $d dates, $b subordinate body (repeatable). Splitting
# "United States. Army. Infantry Division, 4th" on full stops would have been guesswork
# and would break on "Republican Party (U.S. : 1854- )".
module AgentBuilder
  TYPE_BY_TAG = {
    '100' => 'agent_person',
    '110' => 'agent_corporate_entity',
    '111' => 'agent_corporate_entity', # a meeting is a corporate body in ArchivesSpace
    '130' => nil                       # uniform title: not an agent
  }.freeze

  ENDPOINT_BY_TYPE = {
    'agent_person' => '/agents/people',
    'agent_corporate_entity' => '/agents/corporate_entities',
    'agent_family' => '/agents/families'
  }.freeze

  module_function

  def agent_type(marc_tag, family: false)
    return 'agent_family' if family && marc_tag == '100'

    TYPE_BY_TAG[marc_tag]
  end

  def endpoint_for(agent_type)
    ENDPOINT_BY_TYPE[agent_type]
  end

  # "1001 $aAtwood, Margaret,$d1939-" => [["a", "Atwood, Margaret,"], ["d", "1939-"]]
  # Tag is three characters, then two indicators, then the subfields.
  def subfields(marc_key)
    body = marc_key.to_s[5..].to_s
    body.scan(/\$(\w)([^$]*)/).map { |code, value| [code, value.strip] }
  end

  def first_subfield(fields, code)
    fields.find { |c, _| c == code }&.last
  end

  def all_subfields(fields, code)
    fields.select { |c, _| c == code }.map(&:last)
  end

  # Builds the JSONModel for a new agent. `heading` is our display form, used as the
  # sort_name so the agent files where a cataloguer expects it.
  def build(heading:, marc_key:, authority_id:, agent_type:)
    fields = subfields(marc_key)
    name =
      case agent_type
      when 'agent_person' then person_name(fields)
      when 'agent_family' then { 'jsonmodel_type' => 'name_family', 'family_name' => tidy(first_subfield(fields, 'a')) }
      else corporate_name(fields)
      end

    name.merge!(
      'jsonmodel_type' => name['jsonmodel_type'],
      'sort_name' => heading,
      'sort_name_auto_generate' => false,
      # ArchivesSpace's name_source enum: local, nad, ulan, viaf, lcnaf, lcsh, snac.
      # "naf" is rejected outright.
      'source' => 'lcnaf',
      'rules' => 'rda',
      'authority_id' => authority_id,
      'is_display_name' => true
    )

    { 'jsonmodel_type' => agent_type, 'publish' => true, 'names' => [name] }
  end

  # $a carries "Surname, Forename," -- split on the FIRST comma only, so
  # "Bowie, Robert R." keeps the initial with the forename.
  def person_name(fields)
    primary, rest = tidy(first_subfield(fields, 'a')).to_s.split(',', 2)
    {
      'jsonmodel_type' => 'name_person',
      'name_order' => 'inverted',
      'primary_name' => primary.to_s.strip,
      'rest_of_name' => rest.to_s.strip.sub(/,\z/, ''),
      'fuller_form' => strip_parens(first_subfield(fields, 'q')),
      'number' => first_subfield(fields, 'b'),
      'title' => first_subfield(fields, 'c'),
      'dates' => first_subfield(fields, 'd')
    }.compact.reject { |_k, v| v.respond_to?(:empty?) && v.empty? }
  end

  # $a is the parent body and each $b a level below it. ArchivesSpace models only two
  # subordinate levels, so anything deeper is folded into the second.
  def corporate_name(fields)
    subordinates = all_subfields(fields, 'b').map { |s| tidy(s) }
    {
      'jsonmodel_type' => 'name_corporate_entity',
      'primary_name' => tidy(first_subfield(fields, 'a')),
      'subordinate_name_1' => subordinates[0],
      'subordinate_name_2' => join_deeper_levels(subordinates)
    }.compact.reject { |_k, v| v.respond_to?(:empty?) && v.empty? }
  end

  # ArchivesSpace models two subordinate levels; anything deeper is folded in.
  def join_deeper_levels(subordinates)
    deeper = (subordinates[1..] || []).reject { |s| s.to_s.empty? }
    deeper.empty? ? nil : deeper.join('. ')
  end

  # Trailing punctuation is MARC's, not part of the name -- except when the full stop
  # belongs to an initial. Stripping it blindly turned "Bowie, Robert R." into
  # "Bowie, Robert R", losing the initial. SubjectNormalizer already distinguishes
  # the two for the heading work, so reuse it rather than keep a second rule.
  def tidy(value)
    text = value.to_s.strip.sub(/,\z/, '').strip
    return text if SubjectNormalizer.abbreviation?(text)

    text.sub(/\.\z/, '').strip
  end

  def strip_parens(value)
    tidy(value).sub(/\A\(/, '').sub(/\)\z/, '')
  end
end
