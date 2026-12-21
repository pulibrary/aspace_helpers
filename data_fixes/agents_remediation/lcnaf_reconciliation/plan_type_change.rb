# frozen_string_literal: true

require 'csv'
require 'json'
require_relative 'agent_forms'

$stdout.sync = true
EXPORT = ARGV[0] || File.join(__dir__, 'agents_full.jsonl')
CLASSIFIED = File.join(__dir__, 'agents_classified.csv')
OUTPUT = File.join(__dir__, 'type_change_plan.csv')
CACHE = File.join(__dir__, 'authority_cache')

def load(name) = JSON.parse(File.read(File.join(CACHE, name), encoding: 'utf-8'))

lc_records = load('lc_records.json')
lc_labels = load('lc_labels.json')
wikidata = load('wikidata_by_viaf.json')
agents = File.foreach(EXPORT, encoding: 'utf-8').map { |l| JSON.parse(l) }.to_h { |a| [a['uri'], a] }
by_lc = Hash.new { |h, k| h[k] = [] }
agents.each_value do |a|
  lccn = LcNames.lccn(AgentForms.authorized_name(a)['authority_id'].to_s)
  by_lc[lccn] << a if lccn && !AgentForms.authorized_name(a)['authority_id'].to_s.match?(/viaf/i)
end
rows = CSV.read(CLASSIFIED, headers: true, encoding: 'bom|utf-8').map(&:to_h)
          .select { |r| r['hold_reason'].to_s.start_with?('lc_type_mismatch') && agents[r['uri']] }

def lc_for(agent, row, wikidata, lc_labels)
  aid = AgentForms.authorized_name(agent)['authority_id'].to_s
  case row['route']
  when 'lc_id' then [LcNames.lccn(aid), true]
  when 'viaf_wikidata' then [Array(wikidata[ViafLookup.viaf_id(aid)]&.dig('lc')).first, true]
  else
    hit = AgentForms.label_candidates(agent).filter_map { |f| lc_labels[f] }.first
    [hit&.dig('lccn'), hit && hit['label'].to_s.match?(AgentForms::YEAR)]
  end
end

def new_type(record)
  case LcNames.marc_tag(record)
  when '100' then LcNames.family?(record) ? 'agent_family' : 'agent_person'
  when '110', '111', '151' then 'agent_corporate_entity'
  end
end

def own_parts(agent, type)
  name = AgentForms.authorized_name(agent)
  text = AgentForms.parts(name, agent['jsonmodel_type']).slice(*AgentForms::NAME_TEXT_PARTS).values.map { |v| AgentForms.tidy(v) }.join('. ')
  case type
  when 'agent_person'
    surname, rest = text.split(',', 2).map(&:strip)
    { 'primary_name' => surname, 'rest_of_name' => rest }.compact.reject { |_, v| v.empty? }
  when 'agent_family' then { 'family_name' => text }
  else { 'primary_name' => text }
  end
end

plan = rows.map do |row|
  agent = agents[row['uri']]
  lccn, by_id = lc_for(agent, row, wikidata, lc_labels)
  record = lccn && lc_records[lccn]
  target_type = record && new_type(record)
  reasons = []
  reasons << 'LC record not available' unless record && record['status'] == 'found'
  reasons << 'LC type not mappable' if record && target_type.nil?
  reasons << 'same type after all' if target_type == agent['jsonmodel_type']
  unless by_id
    heading = agent['title'].to_s
    reasons << 'name match only, and the name does not look personal' if target_type == 'agent_person' && !heading.include?(',')
    reasons << 'name match only, on a single word' if target_type == 'agent_corporate_entity' && !heading.strip.include?(' ')
  end
  adopt = by_id || target_type == 'agent_corporate_entity'
  parts = if reasons.empty?
            adopt ? AgentForms.lc_parts(record, target_type) : own_parts(agent, target_type)
          end
  existing = adopt && lccn ? by_lc[lccn].find { |a| a['jsonmodel_type'] == target_type && a['uri'] != agent['uri'] } : nil
  name = AgentForms.authorized_name(agent)
  {
    'uri' => agent['uri'], 'from_type' => agent['jsonmodel_type'], 'to_type' => target_type,
    'heading' => agent['title'], 'lc_uri' => lccn && LcNames.uri(lccn), 'lc_label' => record&.dig('label'),
    'adopt_lc' => adopt, 'new_parts' => parts&.to_json, 'new_heading' => parts && AgentForms.heading(parts, target_type),
    'source' => adopt ? 'lcnaf' : name['source'], 'authority_id' => adopt ? LcNames.uri(lccn) : name['authority_id'],
    'rules' => adopt ? 'rda' : name['rules'],
    'existing_target' => existing&.dig('uri'), 'existing_title' => existing&.dig('title'),
    'roles' => Array(agent['linked_agent_roles']).join(';'),
    'action' => reasons.empty? ? (existing ? 'merge_into_existing' : 'recreate') : 'review',
    'reasons' => reasons.join('; ')
  }
end

CSV.open(OUTPUT, 'w', write_headers: true, headers: plan.first.keys) { |csv| plan.each { |r| csv << r.values } }
puts "#{plan.size} agents whose LC record is another type: #{plan.map { |r| r['action'] }.tally}"
puts "by change: #{plan.map { |r| "#{r['from_type'].sub('agent_', '')} -> #{r['to_type'].to_s.sub('agent_', '')}" }.tally}"
puts "LC heading adopted: #{plan.count { |r| r['adopt_lc'] && r['action'] != 'review' }}; own name kept: #{plan.count { |r| !r['adopt_lc'] && r['action'] != 'review' }}"
puts "-> #{OUTPUT}"
