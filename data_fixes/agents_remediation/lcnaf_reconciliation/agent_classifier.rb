# frozen_string_literal: true

require 'json'
require_relative 'agent_forms'

class AgentClassifier
  WRONG_SOURCES = ['', 'lcnaf', 'lcsh'].freeze
  REVIEW_ACTIONS = %w[lc_form_differs].freeze
  VIAF_ROUTES = %w[viaf_wikidata viaf_name].freeze
  NAME_ROUTES = %w[viaf_name label].freeze
  VOCABULARY_RULES = %w[lcsh lcnaf viaf].freeze

  def initialize(agents, wikidata:, lc_records:, lc_labels:, held: Set.new, context_verdicts: {}, dated_matches: {},
                 name_checks: {})
    @context_verdicts = context_verdicts
    @name_checks = name_checks
    @dated_matches = dated_matches
    @wikidata = wikidata
    @lc_records = lc_records
    @lc_labels = lc_labels
    @held = held
    @record_id_counts = agents.flat_map { |a| Array(a['agent_record_identifiers']).map { |r| r['record_identifier'] } }.tally
    @authority_counts = agents.filter_map { |a| authority_key(AgentForms.authorized_name(a)['authority_id']) }.tally
    @known_parents = agents.select { |a| a['jsonmodel_type'] == 'agent_corporate_entity' }.filter_map do |a|
      name = AgentForms.authorized_name(a)
      primary = name['primary_name'].to_s
      next if name['subordinate_name_1'] || primary.match?(AgentForms::BODY_BOUNDARY)

      AgentForms.word_key(AgentForms.tidy(primary))
    end.to_set
  end

  def authority_key(value)
    text = value.to_s
    return nil if text.strip.empty?

    if text.match?(/viaf/i)
      id = ViafLookup.viaf_id(text)
      id && "viaf:#{id}"
    else
      lccn = LcNames.lccn(text)
      lccn && "lc:#{lccn}"
    end
  end

  def classify(agent)
    type = agent['jsonmodel_type']
    name = AgentForms.authorized_name(agent)
    source = name['source'].to_s
    aid = name['authority_id'].to_s.strip
    viaf_like = aid.match?(/viaf/i)
    viaf_id = viaf_like ? ViafLookup.viaf_id(aid) : nil
    lccn = viaf_like ? nil : LcNames.lccn(aid)
    current = AgentForms.parts(name, type)

    cats = AgentForms.structural_issues(agent)
    cats << 'malformed_viaf' if viaf_like && viaf_id.nil?
    cats << 'authority_id_noncanonical' if (viaf_id && aid != ViafLookup.canonical(viaf_id)) || (lccn && aid != LcNames.uri(lccn))
    cats << 'authority_id_unrecognized' if !aid.empty? && !viaf_like && lccn.nil?
    cats << 'authority_source_mismatch' if (viaf_id && source != 'viaf') || (lccn && source != 'lcnaf')
    cats << 'shared_authority_id' if (key = authority_key(aid)) && @authority_counts[key].to_i > 1

    known_viaf = viaf_id || existing_viaf_record_id(agent)
    wd = known_viaf && @wikidata[known_viaf]
    heading = AgentForms.heading(current.transform_values { |v| AgentForms.tidy(v) }, type)
    route, lc, hold = resolve(agent, type, lccn, viaf_id, viaf_like, wd, heading)
    route, lc, hold = dated_alternative(agent, type, route, lc, hold)
    wrong_source = viaf_id.nil? && lccn.nil? && !viaf_like && WRONG_SOURCES.include?(source)
    if hold == 'lc_record_undifferentiated' && route != 'lc_id'
      cats << 'lc_undifferentiated_kept'
      hold = nil
    end

    action, mode, proposed_source, proposed_aid, lc_parts =
      authority_decision(source, route, lc, wrong_source, viaf_id, aid, heading, type)
    review_reason = nil
    if action == 'viaf_to_lcnaf'
      known_years = AgentForms.years("#{heading} #{AgentForms.existence_dates(agent)}")
      unless AgentForms.similar_name?(heading, lc['label']) || name_checked_same?(agent, lc)
        review_reason = 'lc_name_dissimilar'
      end
      review_reason = 'lc_dates_conflict' if AgentForms.dates_conflict?(known_years, lc['label'])
      mode = 'review' if review_reason
    end
    context = nil
    if mode == 'auto' && lc && context_check?(route, type, lc)
      context = @context_verdicts[agent['uri']]
      context = { 'verdict' => 'not_checked' } unless context && context['lc_uri'] == lc['uri']
      unless context['verdict'] == 'same'
        review_reason = "context_#{context['verdict']}"
        mode = 'review'
      end
    end
    if wrong_source && review_reason == 'context_different'
      action = 'lcnaf_to_local'
      mode = 'auto'
      proposed_source = 'local'
      proposed_aid = nil
      lc_parts = nil
      review_reason = nil
      lc = nil
    elsif review_reason == 'context_different'
      cats << 'lc_checked_different'
      action = 'none'
      mode = nil
      proposed_source = source
      proposed_aid = nil
      lc_parts = nil
      review_reason = nil
      lc = nil
    end
    cats << action if action && action != 'none'
    cats << review_reason if review_reason
    final_rules =
      if mode == 'auto' && lc_parts then 'rda'
      elsif VOCABULARY_RULES.include?(name['rules']) then nil
      else name['rules']
      end
    cats << 'rules_vocabulary' if VOCABULARY_RULES.include?(name['rules'])
    final_flags = corporate_flags(type, mode == 'auto' && lc_parts ? lc : nil, name)
    cats << (viaf_id ? 'viaf_to_lcnaf_hold' : 'lc_hold') if hold && !wrong_source

    struct = AgentForms.structural_proposal(agent, known_parents: @known_parents)
    final_parts = mode == 'auto' && lc_parts ? lc_parts : struct['parts']
    final_aid = mode == 'auto' ? proposed_aid : current_authority_uri(aid, viaf_id, lccn)
    final_source = mode == 'auto' ? proposed_source : source
    adopted = mode == 'auto' ? lc : nil
    isni = Array(wd&.dig('isni')) | Array(adopted&.dig('isni'))
    wikidata = Array(wd&.dig('wikidata')) | Array(adopted&.dig('wikidata'))

    ids = AgentForms.proposed_identifiers(
      agent,
      lccn: lc && (mode == 'auto' || route == 'lc_id') ? lc['lccn'] : nil,
      viaf_id: known_viaf, isni: isni, wikidata: wikidata
    )
    record_ids = Array(agent['agent_record_identifiers'])
    entity_ids = Array(agent['agent_identifiers'])
    cats << 'record_id_missing' if record_ids.empty?
    cats << 'record_id_collision' if record_ids.any? { |r| @record_id_counts[r['record_identifier']].to_i > 1 }
    cats << 'entity_id_copy' if entity_ids.any? { |e| record_ids.any? { |r| r['record_identifier'] == e['entity_identifier'] } }
    unlinked = Array(agent['linked_agent_roles']).empty? && Array(agent['related_agents']).empty?
    cats << 'unlinked' if unlinked
    final_heading = AgentForms.heading(final_parts, type)

    {
      'uri' => agent['uri'], 'type' => type, 'title' => agent['title'],
      'held' => @held.include?(agent['uri']),
      'roles' => Array(agent['linked_agent_roles']).join(';'),
      'published_link' => agent['is_linked_to_published_record'],
      'create_time' => agent['create_time'],
      'existence_dates' => AgentForms.existence_dates(agent),
      'source' => source, 'rules' => name['rules'], 'authority_id' => aid,
      'current_heading' => AgentForms.heading(current, type),
      'current_parts' => current.to_json,
      'categories' => cats.uniq.join(';'),
      'route' => route, 'hold_reason' => hold, 'review_reason' => review_reason,
      'context_verdict' => context&.dig('verdict'), 'context_reason' => context&.dig('reason'),
      'lc_uri' => lc&.dig('uri'), 'lc_label' => lc&.dig('label'), 'lc_marc_key' => lc&.dig('marc_key'),
      'viaf_id' => viaf_id, 'isni' => isni.join(' '), 'wikidata' => wikidata.join(' '),
      'authority_action' => action, 'authority_mode' => mode,
      'proposed_source' => proposed_source, 'proposed_authority_id' => proposed_aid,
      'proposed_rules' => lc_parts ? 'rda' : nil, 'final_rules' => final_rules,
      'final_flags' => final_flags&.to_json,
      'lc_parts' => lc_parts&.to_json, 'lc_heading' => lc_parts && AgentForms.heading(lc_parts, type),
      'structural_parts' => struct['parts'].to_json,
      'structural_heading' => AgentForms.heading(struct['parts'], type),
      'structural_basis' => struct['basis'].join(';'), 'structural_review' => struct['review'].join(';'),
      'final_parts' => final_parts.to_json, 'final_heading' => final_heading,
      'final_source' => final_source, 'final_authority_id' => final_aid,
      'name_changes' => final_parts != current,
      'variant_to_keep' => action == 'viaf_to_lcnaf' && words_changed?(current, final_parts, type) ? heading : nil,
      'record_ids_current' => record_ids.map { |r| "#{r['source']}:#{r['record_identifier']}" }.join(' | '),
      'record_ids_proposed' => ids['record'].to_json,
      'entity_ids_current' => entity_ids.map { |e| e['entity_identifier'] }.join(' | '),
      'entity_ids_proposed' => ids['entity'].to_json,
      'unlinked' => unlinked
    }
  end

  def words_changed?(current, final_parts, type)
    key = ->(parts) { AgentForms.word_key(AgentForms.heading(parts.except('dates').transform_values { |v| AgentForms.tidy(v) }, type)) }
    key.call(current) != key.call(final_parts)
  end

  def lc_only_adds_words?(heading, label)
    words = ->(text) { text.to_s.unicode_normalize(:nfc).downcase.scan(/[\p{L}\p{N}]+/).sort }
    ours = words.call(heading)
    theirs = words.call(label)
    ours.tally.all? { |word, n| theirs.count(word) >= n }
  end

  def corporate_flags(type, adopted, name)
    return nil unless type == 'agent_corporate_entity'

    tag = adopted && LcNames.marc_tag(adopted)
    { 'conference_meeting' => tag ? tag == '111' : name['conference_meeting'] == true,
      'jurisdiction' => tag ? tag == '151' : name['jurisdiction'] == true }
  end

  def existing_viaf_record_id(agent)
    Array(agent['agent_record_identifiers']).find { |r| r['source'] == 'viaf' && !r['primary_identifier'] }
                                            &.dig('record_identifier')
  end

  def dated_alternative(agent, type, route, lc, hold)
    return [route, lc, hold] unless lc && context_check?(route, type, lc)

    verdict = @context_verdicts[agent['uri']]
    alternative = @dated_matches[agent['uri']]
    return [route, lc, hold] unless verdict && verdict['lc_uri'] == lc['uri'] && verdict['verdict'] == 'different'
    return [route, lc, hold] unless alternative && alternative['verdict'] == 'same'

    dated_lc, dated_hold = usable_lc(LcNames.lccn(alternative['lc_uri']), type)
    dated_lc ? ['dated_search', dated_lc, nil] : [route, lc, dated_hold || hold]
  end

  def context_check?(route, type, lc)
    NAME_ROUTES.include?(route) && type == 'agent_person' && !lc['label'].to_s.match?(AgentForms::YEAR)
  end

  def name_checked_same?(agent, lc)
    check = @name_checks[agent['uri']]
    check && check['lc_uri'] == lc['uri'] && check['verdict'] == 'same'
  end

  def resolve(agent, type, lccn, viaf_id, viaf_like, wikidata_entry, heading)
    return ['lc_id', *usable_lc(lccn, type)] if lccn

    if viaf_id
      lc_ids = Array(wikidata_entry&.dig('lc'))
      return ['viaf_wikidata', *usable_lc(lc_ids.first, type)] if lc_ids.size == 1
      return ['viaf_wikidata', *one_matching_lc(lc_ids, type, heading)] if lc_ids.size > 1

      return name_match(agent, type, 'viaf_name')
    end
    return [nil, nil, nil] if viaf_like

    name_match(agent, type, 'label')
  end

  def name_match(agent, type, route)
    hit = AgentForms.label_candidates(agent).filter_map { |form| @lc_labels[form] }.first
    hit ? [route, *usable_lc(hit['lccn'], type)] : [nil, nil, nil]
  end

  def one_matching_lc(lc_ids, type, heading)
    matches = lc_ids.filter_map { |id| usable_lc(id, type).first }
                    .select { |record| AgentForms.similar_name?(heading, record['label']) }
                    .uniq { |record| record['lccn'] }
    matches.size == 1 ? [matches.first, nil] : [nil, 'wikidata_has_several_lc_ids']
  end

  def usable_lc(lccn, type, followed: false)
    record = @lc_records[lccn]
    return [nil, 'lc_record_not_fetched'] if record.nil?
    return [nil, 'lc_record_not_found'] unless record['status'] == 'found'

    if record['deprecated']
      return [nil, 'lc_record_deprecated_no_single_replacement'] if followed || record['use_instead'].size != 1

      return usable_lc(record['use_instead'].first, type, followed: true)
    end
    return [nil, 'lc_record_undifferentiated'] if record['undifferentiated']
    return [nil, 'lc_record_is_name_title'] if record['name_title']
    return [nil, 'lc_record_has_no_marc_key'] if record['marc_key'].to_s.empty?
    return [nil, "lc_type_mismatch_#{LcNames.marc_tag(record)}"] if AgentForms.lc_type_mismatch?(record, type)

    [record, nil]
  end

  def current_authority_uri(aid, viaf_id, lccn)
    return ViafLookup.canonical(viaf_id) if viaf_id
    return LcNames.uri(lccn) if lccn

    aid.empty? ? nil : aid
  end

  def authority_decision(source, route, lc, wrong_source, viaf_id, aid, heading, type)
    if lc
      lc_parts = AgentForms.lc_parts(lc, type)
      action =
        if route == 'dated_search' then viaf_id ? 'viaf_to_lcnaf' : (source == 'local' ? 'local_to_lcnaf' : 'lcnaf_confirmed')
        elsif VIAF_ROUTES.include?(route) then 'viaf_to_lcnaf'
        elsif route == 'label' then source == 'local' ? 'local_to_lcnaf' : 'lcnaf_confirmed'
        elsif lc_only_adds_words?(heading, lc['label']) then 'lc_rebuild'
        else 'lc_form_differs'
        end
      mode = REVIEW_ACTIONS.include?(action) ? 'review' : 'auto'
      return [action, mode, 'lcnaf', lc['uri'], lc_parts]
    end
    return ['lcnaf_to_local', 'auto', 'local', nil, nil] if wrong_source
    if viaf_id && (aid != ViafLookup.canonical(viaf_id) || source != 'viaf')
      return ['viaf_normalize', 'auto', 'viaf', ViafLookup.canonical(viaf_id), nil]
    end

    ['none', nil, source, nil, nil]
  end
end
