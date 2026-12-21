# frozen_string_literal: true

require_relative '../../../data_fixes/agents_remediation/lcnaf_reconciliation/agent_update'

RSpec.describe AgentUpdate do
  let(:agent) do
    { 'uri' => '/agents/people/1', 'jsonmodel_type' => 'agent_person',
      'names' => [{ 'jsonmodel_type' => 'name_person', 'authorized' => true, 'is_display_name' => true,
                    'sort_name_auto_generate' => true, 'name_order' => 'inverted', 'primary_name' => 'Smith',
                    'rest_of_name' => 'Logan Pearsall', 'source' => 'viaf',
                    'authority_id' => 'https://viaf.org/viaf/54167307' }],
      'agent_record_identifiers' => [{ 'record_identifier' => 'SMITHLOGANPEARSALL54167307', 'source' => 'viaf',
                                       'primary_identifier' => true }],
      'agent_identifiers' => [{ 'entity_identifier' => 'SMITHLOGANPEARSALL54167307' }] }
  end
  let(:row) do
    { 'authority_mode' => 'auto', 'authority_action' => 'viaf_to_lcnaf', 'proposed_rules' => 'rda',
      'final_parts' => { 'primary_name' => 'Smith', 'rest_of_name' => 'Logan Pearsall', 'dates' => '1865-1946' }.to_json,
      'final_source' => 'lcnaf', 'final_authority_id' => 'http://id.loc.gov/authorities/names/n50013294',
      'variant_to_keep' => '',
      'record_ids_proposed' => [{ 'record_identifier' => 'NjP-person-1', 'source' => 'local', 'primary_identifier' => true },
                                { 'record_identifier' => 'n50013294', 'source' => 'lcnaf', 'primary_identifier' => false },
                                { 'record_identifier' => '54167307', 'source' => 'viaf', 'primary_identifier' => false }].to_json,
      'entity_ids_proposed' => [{ 'entity_identifier' => 'Q328494', 'identifier_type' => 'wikidata' }].to_json }
  end

  it 'applies the LCNAF name, source, authority id, rules and the new identifiers' do
    record, changes = described_class.build(agent, row)
    name = record['names'].first
    expect(name).to include('primary_name' => 'Smith', 'dates' => '1865-1946', 'source' => 'lcnaf',
                            'authority_id' => 'http://id.loc.gov/authorities/names/n50013294', 'rules' => 'rda')
    expect(record['agent_record_identifiers'].map { |r| r['record_identifier'] }).to eq(%w[NjP-person-1 n50013294 54167307])
    expect(record['agent_identifiers']).to eq([{ 'entity_identifier' => 'Q328494', 'identifier_type' => 'wikidata',
                                                 'jsonmodel_type' => 'agent_identifier' }])
    expect(changes).to eq(%w[name source authority_id rules record_ids entity_ids])
  end

  it 'keeps the old VIAF form as an unauthorized name when the words change' do
    record, changes = described_class.build(agent, row.merge('variant_to_keep' => 'Smith, Logan Pearsall'))
    variant = record['names'].last
    expect(variant).to include('primary_name' => 'Smith', 'rest_of_name' => 'Logan Pearsall', 'authorized' => false,
                               'is_display_name' => false, 'source' => 'viaf')
    expect(variant).not_to have_key('authority_id')
    expect(changes).to include('variant_name')
  end

  it 'removes the authority id when the agent becomes local' do
    local = row.merge('authority_action' => 'lcnaf_to_local', 'proposed_rules' => '', 'final_source' => 'local',
                      'final_authority_id' => '', 'final_parts' => { 'primary_name' => 'Smith', 'rest_of_name' => 'Logan Pearsall' }.to_json)
    record, = described_class.build(agent, local)
    expect(record['names'].first).not_to have_key('authority_id')
    expect(record['names'].first['source']).to eq('local')
  end

  it 'switches a manual sort name back to automatic and does not touch the original agent' do
    agent['names'].first['sort_name_auto_generate'] = false
    record, changes = described_class.build(agent, row)
    expect(changes).to include('sort_name_auto', 'name')
    expect(record['names'].first['sort_name_auto_generate']).to be(true)
    expect(agent['names'].first['sort_name_auto_generate']).to be(false)
    expect(agent['names'].first['source']).to eq('viaf')
  end

  it 'clears a vocabulary name stored as Rules' do
    agent['names'].first['rules'] = 'lcsh'
    local = row.merge('authority_mode' => '', 'final_source' => 'viaf', 'final_authority_id' => 'https://viaf.org/viaf/54167307',
                      'final_parts' => { 'primary_name' => 'Smith', 'rest_of_name' => 'Logan Pearsall' }.to_json,
                      'final_rules' => '')
    record, changes = described_class.build(agent, local)
    expect(record['names'].first).not_to have_key('rules')
    expect(changes).to include('rules_cleared')
  end

  it 'sets the conference/meeting flag' do
    agent['jsonmodel_type'] = 'agent_corporate_entity'
    agent['names'].first.merge!('jsonmodel_type' => 'name_corporate_entity', 'conference_meeting' => false)
    meeting = row.merge('final_parts' => { 'primary_name' => 'Smith' }.to_json,
                        'final_flags' => { 'conference_meeting' => true, 'jurisdiction' => false }.to_json)
    record, changes = described_class.build(agent, meeting)
    expect(record['names'].first['conference_meeting']).to be true
    expect(changes).to include('conference_meeting')
  end

  it 'returns nothing when the agent is already in its final state' do
    done = row.merge('final_parts' => { 'primary_name' => 'Smith', 'rest_of_name' => 'Logan Pearsall' }.to_json,
                     'final_source' => 'viaf', 'final_authority_id' => 'https://viaf.org/viaf/54167307',
                     'authority_mode' => '', 'record_ids_proposed' => agent['agent_record_identifiers'].to_json,
                     'entity_ids_proposed' => agent['agent_identifiers'].to_json)
    expect(described_class.build(agent, done)).to eq([nil, []])
  end
end
