# frozen_string_literal: true

require_relative '../../../data_fixes/agents_remediation/lcnaf_reconciliation/subject_style'

RSpec.describe SubjectStyle do
  let(:pu) { '/agents/corporate_entities/1942' }
  let(:students) { [{ 'term' => 'Students', 'term_type' => 'topical' }] }

  it 're-points a subject link to the real agent with the subdivision as a term' do
    record = { 'linked_agents' => [{ 'ref' => '/agents/corporate_entities/4424', 'role' => 'subject', 'terms' => [] }] }
    expect(described_class.move_links(record, '/agents/corporate_entities/4424', pu, students)).to eq(1)
    link = record['linked_agents'].first
    expect(link['ref']).to eq(pu)
    expect(link['terms'].map { |t| [t['term'], t['term_type'], t['vocabulary']] }).to eq([['Students', 'topical', '/vocabularies/1']])
  end

  it 'keeps the relator and appends terms the old link already had' do
    record = { 'linked_agents' => [{ 'ref' => '/agents/people/9868', 'role' => 'subject', 'relator' => 'asn',
                                     'terms' => [{ 'term' => '20th century', 'term_type' => 'temporal' }] }] }
    described_class.move_links(record, '/agents/people/9868', '/agents/people/23061',
                               [{ 'term' => 'Correspondence', 'term_type' => 'genre_form' }])
    link = record['linked_agents'].first
    expect(link['relator']).to eq('asn')
    expect(link['terms'].map { |t| t['term'] }).to eq(['Correspondence', '20th century'])
  end

  it 'collapses twins into one link and leaves other links alone' do
    record = { 'linked_agents' => [
      { 'ref' => '/agents/corporate_entities/4424', 'role' => 'subject', 'terms' => [] },
      { 'ref' => '/agents/corporate_entities/4424', 'role' => 'subject', 'terms' => [] },
      { 'ref' => '/agents/people/1', 'role' => 'creator' }
    ] }
    described_class.move_links(record, '/agents/corporate_entities/4424', pu, students)
    expect(record['linked_agents'].map { |l| l['ref'] }).to eq([pu, '/agents/people/1'])
  end

  it 'does not move a creator link' do
    record = { 'linked_agents' => [{ 'ref' => '/agents/corporate_entities/154', 'role' => 'creator' }] }
    expect(described_class.move_links(record, '/agents/corporate_entities/154', pu, students)).to eq(0)
    expect(record['linked_agents'].first['ref']).to eq('/agents/corporate_entities/154')
  end
end
