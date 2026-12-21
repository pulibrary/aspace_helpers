# frozen_string_literal: true

require_relative '../../../data_fixes/subject_remediation/lcsh_reconciliation/agent_builder'

# Every marc_key below is the real one from id.loc.gov for a heading in our
# should_be_agent set.
RSpec.describe AgentBuilder do
  def name_of(agent) = agent['names'].first

  describe 'personal names' do
    let(:agent) do
      described_class.build(heading: 'Atwood, Margaret, 1939-',
                            marc_key: '1001 $aAtwood, Margaret,$d1939-',
                            authority_id: 'http://id.loc.gov/authorities/names/n79007225',
                            agent_type: 'agent_person')
    end

    it 'splits surname from forename' do
      expect(name_of(agent)['primary_name']).to eq('Atwood')
      expect(name_of(agent)['rest_of_name']).to eq('Margaret')
    end

    it 'keeps the dates out of the name' do
      expect(name_of(agent)['dates']).to eq('1939-')
    end

    it 'records the authority and preserves the heading as sort_name' do
      expect(name_of(agent)['authority_id']).to eq('http://id.loc.gov/authorities/names/n79007225')
      expect(name_of(agent)['sort_name']).to eq('Atwood, Margaret, 1939-')
      expect(name_of(agent)['source']).to eq('lcnaf') # ArchivesSpace rejects "naf"
    end

    it 'captures a fuller form without its parentheses' do
      agent = described_class.build(heading: 'Bowie, Robert R. (Robert Richardson), 1909-2013',
                                    marc_key: '1001 $aBowie, Robert R.$q(Robert Richardson),$d1909-2013',
                                    authority_id: 'x', agent_type: 'agent_person')
      # Splitting on every comma would have made rest_of_name "Robert R" and lost the initial.
      expect(name_of(agent)['primary_name']).to eq('Bowie')
      expect(name_of(agent)['rest_of_name']).to eq('Robert R.')
      expect(name_of(agent)['fuller_form']).to eq('Robert Richardson')
      expect(name_of(agent)['dates']).to eq('1909-2013')
    end
  end

  describe 'corporate names' do
    it 'maps each $b to a subordinate level' do
      agent = described_class.build(heading: 'United States. Army. Infantry Division, 4th',
                                    marc_key: '1101 $aUnited States.$bArmy.$bInfantry Division, 4th',
                                    authority_id: 'x', agent_type: 'agent_corporate_entity')
      expect(name_of(agent)['primary_name']).to eq('United States')
      expect(name_of(agent)['subordinate_name_1']).to eq('Army')
      expect(name_of(agent)['subordinate_name_2']).to eq('Infantry Division, 4th')
    end

    it 'leaves a qualifier in the primary name rather than splitting on its full stop' do
      # "Republican Party (U.S. : 1854- )" would break any full-stop-based split.
      agent = described_class.build(heading: 'Republican Party (U.S. : 1854- )',
                                    marc_key: '1102 $aRepublican Party (U.S. : 1854- )',
                                    authority_id: 'x', agent_type: 'agent_corporate_entity')
      expect(name_of(agent)['primary_name']).to eq('Republican Party (U.S. : 1854- )')
      expect(name_of(agent)).not_to have_key('subordinate_name_1')
    end

    it 'folds a third level into the second, which is as deep as ArchivesSpace goes' do
      agent = described_class.build(heading: 'United States. Army. Corps of Engineers. Division',
                                    marc_key: '1102 $aUnited States.$bArmy.$bCorps of Engineers.$bDivision',
                                    authority_id: 'x', agent_type: 'agent_corporate_entity')
      expect(name_of(agent)['subordinate_name_1']).to eq('Army')
      expect(name_of(agent)['subordinate_name_2']).to eq('Corps of Engineers. Division')
    end

    it 'keeps a full stop that belongs to an initial' do
      agent = described_class.build(heading: 'G.P. Putnam\'s Sons',
                                    marc_key: "1102 $aG.P. Putnam's Sons",
                                    authority_id: 'x', agent_type: 'agent_corporate_entity')
      expect(name_of(agent)['primary_name']).to eq("G.P. Putnam's Sons")
    end
  end

  describe '.agent_type' do
    it 'maps a conference to a corporate body' do
      expect(described_class.agent_type('111')).to eq('agent_corporate_entity')
    end

    it 'treats a family as its own type' do
      expect(described_class.agent_type('100', family: true)).to eq('agent_family')
    end

    it 'refuses a uniform title' do
      expect(described_class.agent_type('130')).to be_nil
    end
  end

  describe '.subfields' do
    it 'skips the tag and indicators' do
      expect(described_class.subfields('1001 $aAtwood, Margaret,$d1939-'))
        .to eq([%w[a] + ['Atwood, Margaret,'], %w[d 1939-]])
    end
  end
end
