# frozen_string_literal: true

require_relative '../../../data_fixes/agents_remediation/lcnaf_reconciliation/agent_forms'

RSpec.describe AgentForms do
  def person(uri, name, extra = {})
    { 'uri' => uri, 'jsonmodel_type' => 'agent_person', 'title' => extra.delete('title') || name['primary_name'],
      'names' => [{ 'authorized' => true, 'sort_name_auto_generate' => true }.merge(name)] }.merge(extra)
  end

  describe '.tidy' do
    it 'strips import punctuation but keeps initials and abbreviations' do
      expect(described_class.tidy('Trigueiros, Luiz.')).to eq('Trigueiros, Luiz')
      expect(described_class.tidy('Bowie, Robert R.')).to eq('Bowie, Robert R.')
      expect(described_class.tidy('Newton, Russell B., Jr.')).to eq('Newton, Russell B., Jr.')
      expect(described_class.tidy(' Azzawi,  Dia, 1939 ')).to eq('Azzawi, Dia, 1939')
      expect(described_class.tidy('Scholz-Hildburghausen, . . .')).to eq('Scholz-Hildburghausen')
      expect(described_class.tidy("Harold Ober Associates\u200F")).to eq('Harold Ober Associates')
    end
  end

  describe '.structural_proposal' do
    it 'moves a class year or a descriptive qualifier into the qualifier' do
      miller = described_class.structural_proposal(person('/a/7', 'primary_name' => 'Miller, John Roberts, Class of 1863'))
      expect(miller['parts']).to eq('primary_name' => 'Miller', 'rest_of_name' => 'John Roberts', 'qualifier' => 'Class of 1863')
      expect(miller['review']).not_to include('dates_in_name')
      newton = described_class.structural_proposal(person('/a/8', 'primary_name' => "Russell B. Newton, Jr. '1948"))
      expect(newton['parts']).to eq('primary_name' => 'Newton', 'rest_of_name' => 'Russell B.', 'suffix' => 'Jr.',
                                    'qualifier' => 'Class of 1948')
      owen = described_class.structural_proposal(person('/a/9', 'primary_name' => 'Seumptewa, Owen (Native American photographer, born 1946)'))
      expect(owen['parts']).to include('primary_name' => 'Seumptewa', 'rest_of_name' => 'Owen',
                                       'qualifier' => 'Native American photographer, born 1946')
    end

    it 'does not flag dates in a corporate name' do
      body = { 'uri' => '/c/1', 'jsonmodel_type' => 'agent_corporate_entity', 'title' => 'x',
               'names' => [{ 'authorized' => true, 'primary_name' => 'Princeton University', 'subordinate_name_1' => 'Class of 1902' }] }
      expect(described_class.structural_issues(body)).not_to include('dates_in_name')
    end

    it 'splits an inverted name with one comma' do
      agent = person('/agents/people/11639', 'primary_name' => 'Tibbetts, Alice Davis')
      proposal = described_class.structural_proposal(agent)
      expect(proposal['parts']).to include('primary_name' => 'Tibbetts', 'rest_of_name' => 'Alice Davis')
      expect(proposal['basis']).to include('one_comma_split')
    end

    it 'splits a name whose extra parts are only titles, suffixes or a date' do
      flavelle = described_class.structural_proposal(person('/a/1', 'primary_name' => 'Flavelle, Joseph Wesley, Sir, bart.'))
      expect(flavelle['parts']).to include('primary_name' => 'Flavelle', 'rest_of_name' => 'Joseph Wesley', 'title' => 'Sir, bart')
      benner = described_class.structural_proposal(person('/a/2', 'primary_name' => 'Benner, D. J., Jr'))
      expect(benner['parts']).to include('primary_name' => 'Benner', 'rest_of_name' => 'D. J.', 'suffix' => 'Jr')
      carton = described_class.structural_proposal(person('/a/3', 'primary_name' => 'Carton de Wiart, Henry, comte, 1869-1951'))
      expect(carton['parts']).to include('primary_name' => 'Carton de Wiart', 'rest_of_name' => 'Henry', 'title' => 'comte',
                                         'dates' => '1869-1951')
      expect(carton['review']).not_to include('dates_in_name')
    end

    it 'keeps the suffix in the heading, so Sr. and Jr. stay distinct' do
      jr = { 'primary_name' => 'Rockefeller', 'rest_of_name' => 'John D.', 'suffix' => 'Jr.' }
      expect(described_class.heading(jr, 'agent_person')).to eq('Rockefeller, John D., Jr.')
      expect(described_class.heading(jr.except('suffix'), 'agent_person')).not_to eq(described_class.heading(jr, 'agent_person'))
    end

    it 'sends names with other material after the forename to review' do
      proposal = described_class.structural_proposal(person('/a/1', 'primary_name' => 'Harlow, Ruth; Middleton, Jennifer; Elovitz, Marc'))
      expect(proposal['parts']['rest_of_name']).to be_nil
      expect(proposal['review']).to include('inverted_runon_multi')
    end

    it 'leaves a corporate body typed as a person alone' do
      proposal = described_class.structural_proposal(person('/a/5', 'primary_name' => 'Great Britain. Parliament, 1917'))
      expect(proposal['parts']).to eq('primary_name' => 'Great Britain. Parliament, 1917')
    end

    it 'moves a trailing date out of an already split name' do
      agent = person('/a/4', 'primary_name' => 'Kehoe', 'rest_of_name' => 'Robert C., 1832-1905')
      proposal = described_class.structural_proposal(agent)
      expect(proposal['parts']).to include('rest_of_name' => 'Robert C.', 'dates' => '1832-1905')
      expect(proposal['basis']).to include('dates_moved')
    end

    it 'does not split off a bare suffix or a date' do
      expect(described_class.structural_proposal(person('/a/1', 'primary_name' => 'Smith, Jr.'))['review'])
        .to include('inverted_runon_multi')
      expect(described_class.structural_proposal(person('/a/2', 'primary_name' => 'Azzawi, 1939'))['review'])
        .to include('inverted_runon_multi')
    end

    it 'tidies trailing punctuation on an already split name' do
      agent = person('/agents/people/11693', 'primary_name' => 'Verheul', 'rest_of_name' => 'Kees.')
      expect(described_class.structural_proposal(agent)['parts']['rest_of_name']).to eq('Kees')
    end
  end

  describe 'subordinate bodies' do
    def corp(name) = { 'jsonmodel_type' => 'agent_corporate_entity', 'names' => [{ 'authorized' => true, 'primary_name' => name }] }

    let(:parents) { Set[described_class.word_key('Princeton University')] }

    it 'splits off the subordinate body when the parent exists as its own agent' do
      proposal = described_class.structural_proposal(corp('Princeton University. Dept. of Religion.'), known_parents: parents)
      expect(proposal['parts']).to include('primary_name' => 'Princeton University', 'subordinate_name_1' => 'Dept. of Religion')
      expect(proposal['review']).not_to include('subordinate_runon')
    end

    it 'puts deeper levels in the second subordinate' do
      proposal = described_class.structural_proposal(corp('Princeton University. Library. Dept. of Rare Books and Special Collections'),
                                                     known_parents: parents)
      expect(proposal['parts']).to include('subordinate_name_1' => 'Library',
                                           'subordinate_name_2' => 'Dept. of Rare Books and Special Collections')
    end

    it 'leaves a name alone when its first part is not a known body' do
      proposal = described_class.structural_proposal(corp('Smith Bros. Fine Books. Rare Department'), known_parents: parents)
      expect(proposal['parts']).not_to have_key('subordinate_name_1')
    end
  end

  describe '.structural_issues' do
    it 'flags subject subdivisions and Princeton subject-like bodies' do
      corp = { 'uri' => '/agents/corporate_entities/154', 'jsonmodel_type' => 'agent_corporate_entity',
               'names' => [{ 'authorized' => true, 'primary_name' => 'Princeton University--Athletics.' }] }
      expect(described_class.structural_issues(corp)).to include('subject_subdivision_in_name', 'princeton_subject_like')
    end

    it 'flags a family record that names a company' do
      fam = { 'jsonmodel_type' => 'agent_family', 'names' => [{ 'family_name' => 'Thomas Houseworth & Co.' }] }
      expect(described_class.structural_issues(fam)).to include('family_not_family')
    end
  end

  describe '.similar_name?' do
    it 'accepts punctuation, diacritics, articles, romanization apostrophes and added dates' do
      expect(described_class.similar_name?('Pétillon, Pierre-Yves', 'Petillon, Pierre Yves')).to be true
      expect(described_class.similar_name?('The Rockefeller Foundation', 'Rockefeller Foundation')).to be true
      expect(described_class.similar_name?('Nāʼôr, Aryē', 'Naor, Arye, 1940-')).to be true
      expect(described_class.similar_name?('Bowie, R. R.', 'Bowie, Robert R. (Robert Richardson), 1909-2013')).to be true
    end

    it 'rejects a different entity or a renamed body' do
      expect(described_class.similar_name?('Scott, Walter E.', 'Maxwell-Scott, Walter, Sir, 1875-1954')).to be false
      expect(described_class.similar_name?('American Field Service', 'AFS Intercultural Programs')).to be false
    end
  end

  describe 'HTML entities and joint names' do
    it 'decodes entities when tidying and flags them' do
      expect(described_class.tidy('Harris &amp; Ewing.')).to eq('Harris & Ewing')
      corp = { 'jsonmodel_type' => 'agent_corporate_entity', 'names' => [{ 'primary_name' => 'Harris &amp; Ewing.' }] }
      expect(described_class.structural_issues(corp)).to include('html_entity')
    end

    it 'sends a person record naming two people to review' do
      agent = person('/a/3', 'primary_name' => 'Yasuji Toita &amp; Chiaki Yoshida')
      expect(described_class.structural_proposal(agent)['review']).to include('several_people_in_one')
    end
  end

  describe '.label_candidates' do
    it 'uses existence dates in LC form and never falls back to the undated name' do
      agent = person('/agents/people/1', { 'primary_name' => 'Smith', 'rest_of_name' => 'Logan Pearsall' },
                     'title' => 'Smith, Logan Pearsall (1865-1946)',
                     'dates_of_existence' => [{ 'date_type_structured' => 'range',
                                                'structured_date_range' => { 'begin_date_standardized' => '1865',
                                                                             'end_date_standardized' => '1946' } }])
      expect(described_class.label_candidates(agent)).to eq(['Smith, Logan Pearsall, 1865-1946'])
    end
  end

  describe '.lc_parts for meetings' do
    it 'keeps the number, date and place of a meeting heading' do
      record = { 'label' => 'Centennial Exhibition (1876 : Philadelphia, Pa.)', 'uri' => 'x',
                 'marc_key' => '1112 $aCentennial Exhibition$d(1876 :$cPhiladelphia, Pa.)' }
      parts = described_class.lc_parts(record, 'agent_corporate_entity')
      expect(parts).to eq('primary_name' => 'Centennial Exhibition', 'dates' => '1876', 'location' => 'Philadelphia, Pa.')
    end

    it 'shows the qualifiers in the comparison heading' do
      parts = { 'primary_name' => 'Paris Peace Conference', 'dates' => '1919-1920' }
      expect(described_class.heading(parts, 'agent_corporate_entity')).to eq('Paris Peace Conference (1919-1920)')
    end
  end

  describe '.lc_type_mismatch?' do
    it 'accepts a personal name for a person and rejects a corporate one' do
      expect(described_class.lc_type_mismatch?({ 'marc_key' => '1001 $aSmith, Logan Pearsall,$d1865-1946' }, 'agent_person')).to be false
      expect(described_class.lc_type_mismatch?({ 'marc_key' => '1102 $aCoop Himmelblau' }, 'agent_person')).to be true
      expect(described_class.lc_type_mismatch?({ 'marc_key' => '1003 $aHanover, House of' }, 'agent_family')).to be false
      expect(described_class.lc_type_mismatch?({ 'marc_key' => '151  $aFrance' }, 'agent_corporate_entity')).to be false
      expect(described_class.lc_type_mismatch?({ 'marc_key' => '151  $aFrance' }, 'agent_person')).to be true
    end
  end

  describe '.proposed_identifiers' do
    it 'builds the agreed scheme' do
      agent = { 'uri' => '/agents/people/11639', 'jsonmodel_type' => 'agent_person' }
      ids = described_class.proposed_identifiers(agent, lccn: 'n50013294', viaf_id: '54167307',
                                                        isni: ['0000000109020460'], wikidata: ['Q328494'])
      expect(ids['record']).to eq([
                                    { 'record_identifier' => 'NjP-person-11639', 'source' => 'local', 'primary_identifier' => true },
                                    { 'record_identifier' => 'n50013294', 'source' => 'lcnaf', 'primary_identifier' => false },
                                    { 'record_identifier' => '54167307', 'source' => 'viaf', 'primary_identifier' => false }
                                  ])
      expect(ids['entity'].map { |e| e['identifier_type'] }).to eq(%w[isni wikidata])
    end

    it 'uses the corporate and family slugs' do
      expect(described_class.record_identifier({ 'uri' => '/agents/corporate_entities/1942',
                                                 'jsonmodel_type' => 'agent_corporate_entity' }))
        .to eq('NjP-corporate_entity-1942')
    end
  end
end
