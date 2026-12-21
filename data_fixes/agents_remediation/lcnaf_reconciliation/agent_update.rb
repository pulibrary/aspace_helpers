# frozen_string_literal: true

require 'json'
require_relative 'agent_forms'

module AgentUpdate
  module_function

  def build(agent, row)
    record = JSON.parse(agent.to_json)
    type = record['jsonmodel_type']
    name = AgentForms.authorized_name(record)
    changes = []
    auto = row['authority_mode'] == 'auto'
    old_parts = AgentForms.parts(name, type)

    final_parts = JSON.parse(row['final_parts'].to_s.empty? ? '{}' : row['final_parts'])
    if name['sort_name_auto_generate'] == false
      name['sort_name_auto_generate'] = true
      changes << 'sort_name_auto'
    end
    if final_parts.any? && final_parts != old_parts
      AgentForms::PARTS.fetch(type).each { |key| name.delete(key) }
      name.merge!(final_parts)
      name['name_order'] ||= 'inverted' if type == 'agent_person'
      changes << 'name'
    end

    final_source = row['final_source'].to_s
    if !final_source.empty? && name['source'].to_s != final_source
      name['source'] = final_source
      changes << 'source'
    end
    final_aid = row['final_authority_id'].to_s
    if name['authority_id'].to_s.strip != final_aid
      final_aid.empty? ? name.delete('authority_id') : name['authority_id'] = final_aid
      changes << 'authority_id'
    end
    if row.key?('final_rules')
      final_rules = row['final_rules'].to_s
      if name['rules'].to_s != final_rules
        final_rules.empty? ? name.delete('rules') : name['rules'] = final_rules
        changes << (final_rules.empty? ? 'rules_cleared' : 'rules')
      end
    elsif auto && row['proposed_rules'] == 'rda' && name['rules'] != 'rda'
      name['rules'] = 'rda'
      changes << 'rules'
    end

    flags = JSON.parse(row['final_flags'].to_s.empty? ? '{}' : row['final_flags'])
    flags.each do |flag, value|
      next if (name[flag] == true) == value

      name[flag] = value
      changes << flag unless changes.include?(flag)
    end

    if auto && row['authority_action'] == 'viaf_to_lcnaf' && changes.include?('name') && !row['variant_to_keep'].to_s.empty?
      record['names'] << variant_name(old_parts, name, type)
      changes << 'variant_name'
    end

    record_ids = JSON.parse(row['record_ids_proposed'].to_s.empty? ? '[]' : row['record_ids_proposed'])
    if record_ids.any? && comparable(record['agent_record_identifiers'], RECORD_KEYS) != comparable(record_ids, RECORD_KEYS)
      record['agent_record_identifiers'] = record_ids.map { |r| r.merge('jsonmodel_type' => 'agent_record_identifier') }
      changes << 'record_ids'
    end
    entity_ids = JSON.parse(row['entity_ids_proposed'].to_s.empty? ? '[]' : row['entity_ids_proposed'])
    if comparable(record['agent_identifiers'], ENTITY_KEYS) != comparable(entity_ids, ENTITY_KEYS)
      record['agent_identifiers'] = entity_ids.map { |e| e.merge('jsonmodel_type' => 'agent_identifier') }
      changes << 'entity_ids'
    end

    return [nil, changes] if changes.empty?

    [record, changes]
  end

  RECORD_KEYS = %w[record_identifier source primary_identifier].freeze
  ENTITY_KEYS = %w[entity_identifier identifier_type].freeze

  def comparable(list, keys) = Array(list).map { |item| item.slice(*keys) }

  def variant_name(old_parts, authorized, type)
    old_parts.transform_values { |v| AgentForms.tidy(v) }.merge(
      'jsonmodel_type' => authorized['jsonmodel_type'],
      'authorized' => false,
      'is_display_name' => false,
      'sort_name_auto_generate' => true,
      'source' => 'viaf'
    ).tap { |n| n['name_order'] = 'inverted' if type == 'agent_person' }
  end
end
