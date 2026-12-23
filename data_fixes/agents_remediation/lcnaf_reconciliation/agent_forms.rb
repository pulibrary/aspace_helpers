# frozen_string_literal: true

require 'cgi'
require 'json'
require_relative '../../subject_remediation/lcsh_reconciliation/subject_normalizer'
require_relative '../../subject_remediation/lcsh_reconciliation/agent_builder'
require_relative 'lc_names'
require_relative 'viaf_lookup'

module AgentForms
  PARTS = {
    'agent_person' => %w[primary_name rest_of_name fuller_form title prefix suffix number dates qualifier],
    'agent_corporate_entity' => %w[primary_name subordinate_name_1 subordinate_name_2 number dates qualifier location],
    'agent_family' => %w[family_name prefix dates qualifier location]
  }.freeze
  NAME_TEXT_PARTS = %w[primary_name rest_of_name subordinate_name_1 subordinate_name_2 family_name].freeze
  TYPE_SLUG = { 'agent_person' => 'person', 'agent_corporate_entity' => 'corporate_entity',
                'agent_family' => 'family' }.freeze
  YEAR = /\b(?:1[0-9]{3}|20[0-9]{2})\b/
  SUBDIVISION = /--|[—–]/
  CORPORATE_WORDS = /\b(?:Inc|Company|Co\.|Corporation|University|College|Society|Library|Association|Press|Museum|Committee|Department|Church|Gallery|Publishers?)\b/
  FAMILY_WORDS = /famil|dynasty|house of|clan/i
  SUFFIX_ONLY = /\A(?:Jr|Sr|II|III|IV)\.?\z/
  HTML_ENTITY = /&(?:amp|lt|gt|quot|apos|#\d+);/
  STOPWORDS = %w[the of on and for in de la le du des von van der al].freeze
  PRINCETON_SUBJECT_WORDS = /\A(?:Students|Faculty|Employees|Alumni and alumnae|Athletics|Sports|History|Buildings|Admission|Graduate students|Undergraduates)\.?\z/i

  module_function

  def authorized_name(agent)
    names = Array(agent['names'])
    names.find { |n| n['authorized'] } || names.first || {}
  end

  def parts(name, type)
    PARTS.fetch(type, []).to_h { |key| [key, name[key]] }.reject { |_, v| v.to_s.strip.empty? }
  end

  def squish(value) = value.to_s.unicode_normalize(:nfc).gsub(/\p{Cf}/, '').gsub(/[[:space:]]+/, ' ').strip

  def tidy(value)
    text = squish(CGI.unescapeHTML(value.to_s))
    loop do
      before = text
      text = text.sub(/[\s,;:]+\z/, '')
      text = text.sub(/\.\z/, '').rstrip while text.end_with?('.') && !SubjectNormalizer.abbreviation?(text)
      return text if text == before
    end
  end

  def word_key(text) = text.to_s.unicode_normalize(:nfc).downcase.gsub(/[^\p{L}\p{N}]/, '')

  def years(text) = text.to_s.scan(YEAR)

  def tokens(text)
    CGI.unescapeHTML(text.to_s).unicode_normalize(:nfkd).gsub(/[\p{Mn}ʼʻ'’‘]/, '').downcase.gsub(YEAR, ' ')
       .scan(/[\p{L}\p{N}]+/) - STOPWORDS
  end

  def similar_name?(current, candidate)
    have = tokens(candidate)
    tokens(current).all? { |t| have.include?(t) || (t.size == 1 && have.any? { |h| h.start_with?(t) }) }
  end

  def dates_conflict?(current_years, candidate)
    theirs = years(candidate)
    current_years.any? && theirs.any? && (current_years & theirs).empty?
  end

  def heading(parts, type)
    case type
    when 'agent_person'
      base = [parts['primary_name'], parts['rest_of_name']].compact.join(', ')
      base = "#{base} (#{parts['fuller_form'].delete('()')})" if parts['fuller_form']
      [base, parts['number'], parts['title'], parts['suffix'], parts['dates']].compact.reject(&:empty?).join(', ')
    when 'agent_corporate_entity'
      base = [parts['primary_name'], parts['subordinate_name_1'], parts['subordinate_name_2']].compact.join('. ')
      qualifiers = [parts['number'], parts['dates'], parts['location']].compact.reject(&:empty?)
      qualifiers.empty? ? base : "#{base} (#{qualifiers.join(' : ')})"
    else
      parts['family_name'].to_s
    end
  end

  def existence_dates(agent)
    date = Array(agent['dates_of_existence']).first
    return nil unless date

    if date['date_type_structured'] == 'range'
      range = date['structured_date_range'] || {}
      from = range['begin_date_standardized'].to_s[0, 4]
      to = range['end_date_standardized'].to_s[0, 4]
      from.empty? ? nil : "#{from}-#{to}"
    else
      single = date['structured_date_single'] || {}
      year = single['date_standardized'].to_s[0, 4]
      return nil if year.empty?

      single['date_role'] == 'end' ? "-#{year}" : "#{year}-"
    end
  end

  def label_candidates(agent)
    type = agent['jsonmodel_type']
    tidy_parts = parts(authorized_name(agent), type).transform_values { |v| tidy(v) }
    base = heading(tidy_parts, type)
    dates = type == 'agent_person' && !tidy_parts['dates'] ? existence_dates(agent) : nil
    forms = dates ? ["#{base}, #{dates}"] : [base]
    forms << squish(agent['title']).sub(/\s*\((\d[^)]*)\)\z/, ', \1')
    forms = forms.reject { |f| years(f).empty? } if forms.any? { |f| years(f).any? }
    forms.flat_map { |f| [f, f.sub(/\.\z/, '')] }.map { |f| squish(f) }.reject(&:empty?).uniq
  end

  def structural_issues(agent)
    type = agent['jsonmodel_type']
    name = authorized_name(agent)
    raw = parts(name, type)
    text = raw.slice(*NAME_TEXT_PARTS)
    issues = []
    issues << 'trailing_punct' if raw.except('dates').any? { |_, v| squish(v).match?(/[.,;:]\z/) && tidy(v) != squish(v) }
    issues << 'whitespace' if raw.any? { |_, v| v.to_s != squish(v) }
    issues << 'html_entity' if raw.any? { |_, v| v.to_s.match?(HTML_ENTITY) }
    issues << 'several_people_in_one' if type == 'agent_person' && text.values.join(' ').match?(/&|\band\b/i)
    issues << 'inverted_runon' if type == 'agent_person' && raw['primary_name'].to_s.include?(',') && !raw['rest_of_name']
    issues << 'dates_in_name' if type != 'agent_corporate_entity' && text.values.any? { |v| v.match?(YEAR) }
    issues << 'subordinate_runon' if type == 'agent_corporate_entity' && !raw['subordinate_name_1'] &&
                                     raw['primary_name'].to_s.match?(/\p{L}{2,}\. +\p{Lu}/)
    issues << 'subject_subdivision_in_name' if text.values.any? { |v| v.match?(SUBDIVISION) }
    issues << 'princeton_subject_like' if princeton_subject_like?(raw, type)
    issues << 'sort_name_manual' if name['sort_name_auto_generate'] == false
    issues.concat(type_issues(raw, type))
  end

  def princeton_subject_like?(raw, type)
    return false unless type == 'agent_corporate_entity' && raw['primary_name'].to_s.start_with?('Princeton University')

    last = raw['subordinate_name_2'] || raw['subordinate_name_1'] ||
           raw['primary_name'].split(/\.\s+|\s*--\s*/).drop(1).last
    last.to_s.split(/\s*--\s*/).last.to_s.strip.match?(PRINCETON_SUBJECT_WORDS)
  end

  def type_issues(raw, type)
    full = raw.slice(*NAME_TEXT_PARTS).values.join(' ')
    case type
    when 'agent_person'
      [('looks_corporate' if full.match?(CORPORATE_WORDS)), ('looks_family' if full.match?(/\bfamily\b/i))].compact
    when 'agent_family'
      full.match?(FAMILY_WORDS) ? [] : ['family_not_family']
    else
      []
    end
  end

  TITLE_WORDS = /\A(?:Sir|Lord|Lady|Dame|Mrs|Mr|Miss|Rev|Dr|Count|Countess|Comte|Comtesse|Baron|Baroness|Earl|Duke|Duchess|Marquis|Viscount|Bart|Bp)\.?\z/i
  DATE_SEGMENT = /\A(?:(?:b|d|fl|ca)\.\s*)?\d{4}\??(?:-(?:\d{4}\??)?)?\z|\A-\d{4}\z/
  BODY_BOUNDARY = /(?<=\.)\s+(?=\p{Lu})/

  def structural_proposal(agent, known_parents: Set.new)
    type = agent['jsonmodel_type']
    raw = parts(authorized_name(agent), type)
    proposed = raw.transform_values { |v| tidy(v) }
    basis = []
    basis << 'punctuation' if proposed != raw
    review = []
    handled = []
    if type == 'agent_person' && !proposed.values.join(' ').match?(/\p{Ll}{2,}\.\s+\p{Lu}/) && type_issues(raw, type).empty?
      move_qualifier(proposed, basis, handled)
      split_person(proposed, basis, review, handled)
      move_trailing_dates(proposed, basis, handled)
    elsif type == 'agent_corporate_entity'
      split_subordinates(proposed, basis, handled, known_parents)
    end
    flagged = structural_issues(agent) & %w[dates_in_name subordinate_runon subject_subdivision_in_name several_people_in_one
                                            princeton_subject_like sort_name_manual looks_corporate
                                            looks_family family_not_family]
    review.concat(flagged - handled)
    { 'parts' => proposed, 'basis' => basis, 'review' => review }
  end

  def split_person(proposed, basis, review, handled)
    return unless proposed['primary_name'].to_s.include?(',') && !proposed['rest_of_name']

    segments = proposed['primary_name'].split(',').map(&:strip)
    surname, forename, *extra = segments
    if segments.size == 2 && !forename.to_s.empty? && !forename.match?(/\d/) && !forename.match?(SUFFIX_ONLY)
      proposed['primary_name'] = surname
      proposed['rest_of_name'] = forename
      basis << 'one_comma_split'
    elsif segments.size >= 3 && !forename.to_s.empty? && !forename.match?(/\d/) &&
          extra.all? { |e| e.match?(SUFFIX_ONLY) || e.match?(TITLE_WORDS) || e.match?(DATE_SEGMENT) } &&
          extra.count { |e| e.match?(DATE_SEGMENT) } <= 1
      proposed['primary_name'] = surname
      proposed['rest_of_name'] = forename
      suffixes = extra.select { |e| e.match?(SUFFIX_ONLY) }
      titles = extra.select { |e| e.match?(TITLE_WORDS) }
      date = extra.find { |e| e.match?(DATE_SEGMENT) }
      proposed['suffix'] = suffixes.join(', ') if suffixes.any? && !proposed['suffix']
      proposed['title'] = titles.join(', ') if titles.any? && !proposed['title']
      proposed['dates'] = date if date && !proposed['dates']
      basis << 'suffix_title_split'
      handled << 'dates_in_name' if date
    else
      review << 'inverted_runon_multi'
    end
  end

  CLASS_YEAR = /\A(.+?),?\s+(?:Class of\s+|')(\d{4})\z/
  PAREN_QUALIFIER = /\A([^()]+?)\s*\(([^()]*\p{L}[^()]*\d{4}[^()]*)\)\z/

  def move_qualifier(proposed, basis, handled)
    return if proposed['rest_of_name'] || proposed['qualifier']

    text = proposed['primary_name'].to_s
    if (match = text.match(CLASS_YEAR))
      name = match[1]
      qualifier = "Class of #{match[2]}"
    elsif (match = text.match(PAREN_QUALIFIER))
      name = match[1]
      qualifier = match[2].strip
    else
      return
    end
    name = tidy(name)
    suffix = name[/,\s*((?:Jr|Sr|II|III|IV)\.?)\z/, 1]
    name = name.sub(/,\s*(?:Jr|Sr|II|III|IV)\.?\z/, '') if suffix
    if name.include?(',')
      surname, forename = name.split(',', 2).map(&:strip)
    else
      words = name.split
      return if words.size < 2 || !words.all? { |w| w.match?(/\A\p{Lu}/) }

      surname = words.pop
      forename = words.join(' ')
    end
    return if forename.to_s.empty? || forename.include?(',')

    proposed['primary_name'] = surname
    proposed['rest_of_name'] = forename
    proposed['suffix'] = suffix if suffix && !proposed['suffix']
    proposed['qualifier'] = qualifier
    basis << 'qualifier_moved'
    handled << 'dates_in_name'
  end

  def move_trailing_dates(proposed, basis, handled)
    key = proposed['rest_of_name'] ? 'rest_of_name' : 'primary_name'
    text = proposed[key].to_s
    match = text.match(/\A(.+?),\s*(\S.*)\z/)
    return unless match && match[2].match?(DATE_SEGMENT) && !proposed['dates']
    return if key == 'primary_name' && !proposed['rest_of_name'] && !match[1].include?(' ')

    proposed[key] = match[1].strip
    proposed['dates'] = match[2].strip
    basis << 'dates_moved'
    handled << 'dates_in_name'
  end

  def split_subordinates(proposed, basis, handled, known_parents)
    return if proposed['subordinate_name_1']

    pieces = proposed['primary_name'].to_s.split(BODY_BOUNDARY).each_with_object([]) do |piece, out|
      if out.any? && SubjectNormalizer.abbreviation?(out.last)
        out[-1] = "#{out.last} #{piece}"
      else
        out << piece
      end
    end
    return if pieces.size < 2 || !known_parents.include?(word_key(tidy(pieces.first)))

    proposed['primary_name'] = tidy(pieces[0])
    proposed['subordinate_name_1'] = tidy(pieces[1])
    proposed['subordinate_name_2'] = pieces[2..].map { |p| tidy(p) }.join('. ') if pieces.size > 2
    basis << 'subordinate_split'
    handled << 'subordinate_runon'
  end

  def lc_parts(record, type)
    built = AgentBuilder.build(heading: record['label'], marc_key: record['marc_key'],
                               authority_id: record['uri'], agent_type: type)['names'].first
    result = parts(built, type).transform_values { |v| tidy(v) }
    return result unless type == 'agent_corporate_entity'

    result.merge(meeting_qualifiers(record['marc_key']))
  end

  def meeting_qualifiers(marc_key)
    fields = AgentBuilder.subfields(marc_key)
    clean = ->(code) { AgentBuilder.first_subfield(fields, code).to_s.delete('()').sub(/\s*[:;,]\s*\z/, '').strip }
    { 'number' => clean.call('n'), 'dates' => clean.call('d'), 'location' => clean.call('c') }
      .reject { |_, v| v.empty? }
  end

  def lc_type_mismatch?(record, type)
    tag = LcNames.marc_tag(record)
    case type
    when 'agent_person' then tag != '100' || LcNames.family?(record)
    when 'agent_family' then tag != '100' || !LcNames.family?(record)
    else !%w[110 111 151].include?(tag)
    end
  end

  def endpoint_for(type) = AgentBuilder.endpoint_for(type)

  def record_identifier(agent)
    "NjP-#{TYPE_SLUG.fetch(agent['jsonmodel_type'])}-#{agent['uri'].to_s.split('/').last}"
  end

  def proposed_identifiers(agent, lccn: nil, viaf_id: nil, isni: [], wikidata: [])
    record = [{ 'record_identifier' => record_identifier(agent), 'source' => 'local', 'primary_identifier' => true }]
    record << { 'record_identifier' => lccn, 'source' => 'lcnaf', 'primary_identifier' => false } if lccn
    record << { 'record_identifier' => viaf_id, 'source' => 'viaf', 'primary_identifier' => false } if viaf_id
    entity = isni.map { |id| { 'entity_identifier' => id, 'identifier_type' => 'isni' } } +
             wikidata.map { |id| { 'entity_identifier' => id, 'identifier_type' => 'wikidata' } }
    { 'record' => record, 'entity' => entity }
  end
end
