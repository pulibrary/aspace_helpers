# frozen_string_literal: true

require_relative '../../../data_fixes/agents_remediation/lcnaf_reconciliation/agent_classifier'

RSpec.describe AgentClassifier do
  let(:smith_lc) do
    { 'status' => 'found', 'lccn' => 'n50013294', 'uri' => 'http://id.loc.gov/authorities/names/n50013294',
      'label' => 'Smith, Logan Pearsall, 1865-1946', 'marc_key' => '1001 $aSmith, Logan Pearsall,$d1865-1946',
      'deprecated' => false, 'name_title' => false, 'undifferentiated' => false, 'use_instead' => [],
      'isni' => ['0000000109020460'], 'wikidata' => ['Q328494'] }
  end
  let(:smith_wd) { { 'wikidata' => ['Q328494'], 'lc' => ['n50013294'], 'isni' => ['0000000109020460'] } }
  let(:existence) do
    { 'dates_of_existence' => [{ 'date_type_structured' => 'range',
                                 'structured_date_range' => { 'begin_date_standardized' => '1865',
                                                              'end_date_standardized' => '1946' } }] }
  end

  def agent(uri, name, extra = {})
    { 'uri' => uri, 'jsonmodel_type' => 'agent_person', 'title' => name['primary_name'],
      'linked_agent_roles' => ['creator'],
      'names' => [{ 'authorized' => true, 'sort_name_auto_generate' => true }.merge(name)] }.merge(extra)
  end

  def classifier(agents, wikidata: {}, records: {}, labels: {}, verdicts: {})
    described_class.new(agents, wikidata: wikidata, lc_records: records, lc_labels: labels, context_verdicts: verdicts)
  end

  def viaf_smith(extra = {})
    agent('/agents/people/1', { 'primary_name' => 'Smith', 'rest_of_name' => 'Logan Pearsall', 'source' => 'viaf',
                                'authority_id' => 'https://viaf.org/viaf/54167307' }, extra)
  end

  it 'switches a VIAF name to LCNAF through Wikidata and keeps the VIAF id as a secondary record id' do
    smith = viaf_smith
    row = classifier([smith], wikidata: { '54167307' => smith_wd }, records: { 'n50013294' => smith_lc }).classify(smith)
    expect(row).to include('authority_action' => 'viaf_to_lcnaf', 'authority_mode' => 'auto', 'route' => 'viaf_wikidata',
                           'final_source' => 'lcnaf', 'final_authority_id' => smith_lc['uri'], 'proposed_rules' => 'rda')
    expect(JSON.parse(row['final_parts'])).to include('dates' => '1865-1946')
    expect(JSON.parse(row['record_ids_proposed']).map { |r| r['source'] }).to eq(%w[local lcnaf viaf])
    expect(JSON.parse(row['entity_ids_proposed']).map { |e| e['identifier_type'] }).to eq(%w[isni wikidata])
  end

  it 'falls back to an exact LCNAF name match when Wikidata has no LC id' do
    smith = viaf_smith(existence)
    row = classifier([smith], wikidata: { '54167307' => nil }, records: { 'n50013294' => smith_lc },
                              labels: { 'Smith, Logan Pearsall, 1865-1946' => { 'lccn' => 'n50013294' } }).classify(smith)
    expect(row).to include('authority_action' => 'viaf_to_lcnaf', 'route' => 'viaf_name', 'authority_mode' => 'auto')
  end

  it 'sends a VIAF switch to review when the LC name looks like someone else' do
    scott = agent('/agents/people/29287', 'primary_name' => 'Scott', 'rest_of_name' => 'Walter E.', 'source' => 'viaf',
                                          'authority_id' => 'https://viaf.org/viaf/1')
    lc = smith_lc.merge('label' => 'Maxwell-Scott, Walter, Sir, 1875-1954',
                        'marc_key' => '1001 $aMaxwell-Scott, Walter,$cSir,$d1875-1954')
    row = classifier([scott], wikidata: { '1' => smith_wd }, records: { 'n50013294' => lc }).classify(scott)
    expect(row).to include('authority_action' => 'viaf_to_lcnaf', 'authority_mode' => 'review',
                           'review_reason' => 'lc_name_dissimilar', 'final_source' => 'viaf')
  end

  it 'picks the one LC record whose name matches when Wikidata lists several' do
    pseudonym = smith_lc.merge('lccn' => 'n93099439', 'uri' => 'http://id.loc.gov/authorities/names/n93099439',
                               'label' => 'Snow, Sidney', 'marc_key' => '1000 $aSnow, Sidney')
    wd = smith_wd.merge('lc' => %w[n93099439 n50013294])
    row = classifier([viaf_smith], wikidata: { '54167307' => wd },
                                   records: { 'n50013294' => smith_lc, 'n93099439' => pseudonym }).classify(viaf_smith)
    expect(row).to include('lc_uri' => smith_lc['uri'], 'hold_reason' => nil, 'authority_mode' => 'auto')
    both = classifier([viaf_smith], wikidata: { '54167307' => wd },
                                    records: { 'n50013294' => smith_lc, 'n93099439' => smith_lc.merge('lccn' => 'n93099439') })
    expect(both.classify(viaf_smith)['hold_reason']).to eq('wikidata_has_several_lc_ids')
  end

  it 'adopts an LC form with a dissimilar name once it has been checked as the same' do
    lc = smith_lc.merge('label' => 'Pearsall Smith, L., 1865-1946')
    checks = { '/agents/people/1' => { 'lc_uri' => lc['uri'], 'verdict' => 'same' } }
    plain = classifier([viaf_smith], wikidata: { '54167307' => smith_wd }, records: { 'n50013294' => lc })
    expect(plain.classify(viaf_smith)['review_reason']).to eq('lc_name_dissimilar')
    checked = described_class.new([viaf_smith], wikidata: { '54167307' => smith_wd }, lc_records: { 'n50013294' => lc },
                                                lc_labels: {}, name_checks: checks)
    expect(checked.classify(viaf_smith)).to include('review_reason' => nil, 'authority_mode' => 'auto')
  end

  it 'sends a VIAF switch to review when the dates disagree' do
    adams = agent('/agents/people/9969', { 'primary_name' => 'Adams', 'rest_of_name' => 'Henry', 'source' => 'viaf',
                                           'authority_id' => 'https://viaf.org/viaf/1' },
                  'dates_of_existence' => [{ 'date_type_structured' => 'range',
                                             'structured_date_range' => { 'begin_date_standardized' => '1944' } }])
    lc = smith_lc.merge('label' => 'Adams, Henry, 1943-2020', 'marc_key' => '1001 $aAdams, Henry,$d1943-2020')
    row = classifier([adams], wikidata: { '1' => smith_wd }, records: { 'n50013294' => lc }).classify(adams)
    expect(row['review_reason']).to eq('lc_dates_conflict')
  end

  describe 'undated personal names matched on the name alone' do
    let(:segre_lc) do
      smith_lc.merge('lccn' => 'n89140071', 'uri' => 'http://id.loc.gov/authorities/names/n89140071',
                     'label' => 'Segre, D.', 'marc_key' => '10010$aSegre, D.')
    end
    let(:segre) do
      agent('/agents/people/29343', 'primary_name' => 'Segre', 'rest_of_name' => 'D.', 'source' => 'viaf',
                                    'authority_id' => 'https://viaf.org/viaf/2')
    end

    def segre_row(verdicts)
      classifier([segre], wikidata: { '2' => nil }, records: { 'n89140071' => segre_lc },
                          labels: { 'Segre, D.' => { 'lccn' => 'n89140071' } }, verdicts: verdicts).classify(segre)
    end

    it 'goes to review until its context has been checked' do
      expect(segre_row({})).to include('authority_mode' => 'review', 'review_reason' => 'context_not_checked')
    end

    it 'keeps its own form, off the review list, when the context points to someone else' do
      verdict = { '/agents/people/29343' => { 'verdict' => 'different', 'reason' => 'radiologist vs Israeli politics',
                                              'lc_uri' => segre_lc['uri'] } }
      expect(segre_row(verdict)).to include('authority_mode' => nil, 'review_reason' => nil, 'lc_uri' => nil,
                                            'final_source' => 'viaf', 'authority_action' => 'none')
      expect(segre_row(verdict)['categories']).to include('lc_checked_different')
      expect(JSON.parse(segre_row(verdict)['entity_ids_proposed'])).to eq([])
    end

    it 'switches when the context confirms the person' do
      verdict = { '/agents/people/29343' => { 'verdict' => 'same', 'reason' => 'x', 'lc_uri' => segre_lc['uri'] } }
      expect(segre_row(verdict)).to include('authority_mode' => 'auto', 'final_source' => 'lcnaf', 'context_verdict' => 'same')
    end

    it 'adopts a dated LC heading confirmed by context when the undated match was a different person' do
      dated_lc = smith_lc.merge('lccn' => 'n80000001', 'uri' => 'http://id.loc.gov/authorities/names/n80000001',
                                'label' => 'Segre, D. (Dan), 1922-2011', 'marc_key' => '1001 $aSegre, D.$q(Dan),$d1922-2011')
      classifier_with = described_class.new([segre], wikidata: { '2' => nil }, lc_labels: { 'Segre, D.' => { 'lccn' => 'n89140071' } },
                                                     lc_records: { 'n89140071' => segre_lc, 'n80000001' => dated_lc },
                                                     context_verdicts: { '/agents/people/29343' => { 'verdict' => 'different', 'lc_uri' => segre_lc['uri'] } },
                                                     dated_matches: { '/agents/people/29343' => { 'verdict' => 'same', 'lc_uri' => dated_lc['uri'] } })
      row = classifier_with.classify(segre)
      expect(row).to include('route' => 'dated_search', 'authority_action' => 'viaf_to_lcnaf', 'authority_mode' => 'auto',
                             'final_authority_id' => dated_lc['uri'])
    end

    it 'does not record the LC id of a match that is still in review' do
      lcnaf_segre = agent('/agents/people/29343', 'primary_name' => 'Segre', 'rest_of_name' => 'D.', 'source' => 'lcnaf')
      row = described_class.new([lcnaf_segre], wikidata: {}, lc_records: { 'n89140071' => segre_lc },
                                               lc_labels: { 'Segre, D.' => { 'lccn' => 'n89140071' } },
                                               context_verdicts: { '/agents/people/29343' => { 'verdict' => 'unclear', 'lc_uri' => segre_lc['uri'] } })
                           .classify(lcnaf_segre)
      expect(row['authority_mode']).to eq('review')
      expect(JSON.parse(row['record_ids_proposed']).map { |r| r['source'] }).to eq(%w[local])
    end

    it 'sets a wrongly sourced lcnaf name to local when its only LCNAF match is a different person' do
      lcnaf_segre = agent('/agents/people/29343', 'primary_name' => 'Segre', 'rest_of_name' => 'D.', 'source' => 'lcnaf')
      row = described_class.new([lcnaf_segre], wikidata: {}, lc_records: { 'n89140071' => segre_lc },
                                               lc_labels: { 'Segre, D.' => { 'lccn' => 'n89140071' } },
                                               context_verdicts: { '/agents/people/29343' => { 'verdict' => 'different', 'lc_uri' => segre_lc['uri'] } })
                           .classify(lcnaf_segre)
      expect(row).to include('authority_action' => 'lcnaf_to_local', 'final_source' => 'local', 'final_authority_id' => nil)
      expect(JSON.parse(row['record_ids_proposed']).map { |r| r['source'] }).to eq(%w[local])
      expect(JSON.parse(row['entity_ids_proposed'])).to eq([])
    end

    it 'ignores a verdict that was made about a different LC record' do
      verdict = { '/agents/people/29343' => { 'verdict' => 'same', 'reason' => 'x',
                                              'lc_uri' => 'http://id.loc.gov/authorities/names/n00000001' } }
      expect(segre_row(verdict)).to include('authority_mode' => 'review', 'review_reason' => 'context_not_checked')
    end
  end

  it 'keeps the secondary VIAF record id on an agent that already switched to LCNAF' do
    switched = agent('/agents/people/31138', { 'primary_name' => 'Smith', 'rest_of_name' => 'Logan Pearsall', 'dates' => '1865-1946',
                                               'source' => 'lcnaf', 'authority_id' => smith_lc['uri'], 'rules' => 'rda' },
                     'agent_record_identifiers' => [
                       { 'record_identifier' => 'NjP-person-31138', 'source' => 'local', 'primary_identifier' => true },
                       { 'record_identifier' => 'n50013294', 'source' => 'lcnaf', 'primary_identifier' => false },
                       { 'record_identifier' => '54167307', 'source' => 'viaf', 'primary_identifier' => false }
                     ])
    wd = { '54167307' => smith_wd.merge('isni' => %w[0000000109020460 0000000099999999]) }
    row = classifier([switched], records: { 'n50013294' => smith_lc }, wikidata: wd).classify(switched)
    expect(JSON.parse(row['record_ids_proposed']).map { |r| r['record_identifier'] }).to eq(%w[NjP-person-31138 n50013294 54167307])
    expect(JSON.parse(row['entity_ids_proposed']).map { |e| e['entity_identifier'] })
      .to eq(%w[0000000109020460 0000000099999999 Q328494])
  end

  it 'holds a VIAF agent whose Wikidata item has several LC ids' do
    smith = viaf_smith
    row = classifier([smith], wikidata: { '54167307' => smith_wd.merge('lc' => %w[n1 n2]) }).classify(smith)
    expect(row['hold_reason']).to eq('wikidata_has_several_lc_ids')
    expect(row['categories']).to include('viaf_to_lcnaf_hold')
    expect(row['final_source']).to eq('viaf')
  end

  it 'holds an undifferentiated LC record' do
    smith = agent('/agents/people/1', 'primary_name' => 'Smith', 'source' => 'lcnaf',
                                      'authority_id' => 'http://id.loc.gov/authorities/names/n50013294')
    row = classifier([smith], records: { 'n50013294' => smith_lc.merge('undifferentiated' => true) }).classify(smith)
    expect(row['hold_reason']).to eq('lc_record_undifferentiated')
  end

  it 'follows a deprecated LC record to its single replacement' do
    smith = agent('/agents/people/1', 'primary_name' => 'Smith', 'source' => 'lcnaf',
                                      'authority_id' => 'http://id.loc.gov/authorities/names/n79000001')
    old = { 'status' => 'found', 'lccn' => 'n79000001', 'deprecated' => true, 'use_instead' => ['n50013294'] }
    row = classifier([smith], records: { 'n79000001' => old, 'n50013294' => smith_lc }).classify(smith)
    expect(row['lc_uri']).to eq(smith_lc['uri'])
  end

  it 'confirms an lcnaf name without an id when LC has the exact label' do
    smith = agent('/agents/people/2', { 'primary_name' => 'Smith', 'rest_of_name' => 'Logan Pearsall', 'source' => 'lcnaf' },
                  existence)
    row = classifier([smith], records: { 'n50013294' => smith_lc },
                              labels: { 'Smith, Logan Pearsall, 1865-1946' => { 'lccn' => 'n50013294' } }).classify(smith)
    expect(row).to include('authority_action' => 'lcnaf_confirmed', 'route' => 'label', 'final_source' => 'lcnaf')
  end

  it 'clears Rules holding a vocabulary name, but sets rda when the LC form is adopted' do
    garfield = agent('/agents/corporate_entities/2162', 'primary_name' => 'A. G. Garfield', 'source' => 'local', 'rules' => 'lcsh')
    garfield['jsonmodel_type'] = 'agent_corporate_entity'
    row = classifier([garfield]).classify(garfield)
    expect(row['final_rules']).to be_nil
    expect(row['categories']).to include('rules_vocabulary')
    smith = viaf_smith.tap { |a| a['names'].first['rules'] = 'viaf' }
    expect(classifier([smith], wikidata: { '54167307' => smith_wd }, records: { 'n50013294' => smith_lc })
             .classify(smith)['final_rules']).to eq('rda')
  end

  it 'flags an adopted LC meeting heading as a conference/meeting and a 151 as a jurisdiction' do
    meeting_lc = smith_lc.merge('label' => 'Paris Peace Conference (1919-1920)', 'marc_key' => '1112 $aParis Peace Conference$d(1919-1920)')
    paris = agent('/agents/corporate_entities/3792', 'primary_name' => 'Paris Peace Conference', 'source' => 'lcnaf',
                                                     'authority_id' => smith_lc['uri'])
    paris['jsonmodel_type'] = 'agent_corporate_entity'
    row = classifier([paris], records: { 'n50013294' => meeting_lc }).classify(paris)
    expect(JSON.parse(row['final_flags'])).to eq('conference_meeting' => true, 'jurisdiction' => false)
    france_lc = smith_lc.merge('label' => 'France', 'marc_key' => '151  $aFrance')
    france = agent('/agents/corporate_entities/9', 'primary_name' => 'France', 'source' => 'lcnaf', 'authority_id' => smith_lc['uri'])
    france['jsonmodel_type'] = 'agent_corporate_entity'
    expect(JSON.parse(classifier([france], records: { 'n50013294' => france_lc }).classify(france)['final_flags']))
      .to eq('conference_meeting' => false, 'jurisdiction' => true)
  end

  it 'sets an unmatched lcnaf, lcsh or empty source to local' do
    %w[lcnaf lcsh].push(nil).each do |source|
      doe = agent('/agents/people/4', 'primary_name' => 'Doe', 'rest_of_name' => 'Jane', 'source' => source)
      row = classifier([doe]).classify(doe)
      expect(row).to include('authority_action' => 'lcnaf_to_local', 'final_source' => 'local', 'final_authority_id' => nil)
      expect(JSON.parse(row['record_ids_proposed']).map { |r| r['source'] }).to eq(%w[local])
      expect(JSON.parse(row['entity_ids_proposed'])).to eq([])
    end
  end

  it 'adopts the LC heading for a local name that matches it exactly with dates' do
    smith = agent('/agents/people/5', 'primary_name' => 'Smith', 'rest_of_name' => 'Logan Pearsall', 'source' => 'local',
                                      'dates' => '1865-1946')
    row = classifier([smith], records: { 'n50013294' => smith_lc },
                              labels: { 'Smith, Logan Pearsall, 1865-1946' => { 'lccn' => 'n50013294' } }).classify(smith)
    expect(row).to include('authority_action' => 'local_to_lcnaf', 'authority_mode' => 'auto', 'final_source' => 'lcnaf',
                           'final_rules' => 'rda')
  end

  it 'context-checks an undated local personal name before adopting the LC heading' do
    lc = smith_lc.merge('label' => 'Woodward, Ralph', 'marc_key' => '1001 $aWoodward, Ralph')
    ralph = agent('/agents/people/6', 'primary_name' => 'Woodward', 'rest_of_name' => 'Ralph', 'source' => 'local')
    unchecked = classifier([ralph], records: { 'n50013294' => lc },
                                    labels: { 'Woodward, Ralph' => { 'lccn' => 'n50013294' } }).classify(ralph)
    expect(unchecked).to include('authority_mode' => 'review', 'review_reason' => 'context_not_checked', 'final_source' => 'local')
    same = classifier([ralph], records: { 'n50013294' => lc }, labels: { 'Woodward, Ralph' => { 'lccn' => 'n50013294' } },
                               verdicts: { '/agents/people/6' => { 'verdict' => 'same', 'lc_uri' => lc['uri'] } }).classify(ralph)
    expect(same).to include('authority_mode' => 'auto', 'final_source' => 'lcnaf')
  end

  it 'flags shared authority ids, unlinked agents and copied entity ids' do
    a = agent('/agents/people/11693', { 'primary_name' => 'Verheul', 'source' => 'viaf',
                                        'authority_id' => 'https://viaf.org/viaf/164434840' },
              'linked_agent_roles' => [],
              'agent_record_identifiers' => [{ 'record_identifier' => 'VERHEULKEES164434840' }],
              'agent_identifiers' => [{ 'entity_identifier' => 'VERHEULKEES164434840' }])
    b = agent('/agents/people/8681', 'primary_name' => 'Verheul', 'source' => 'viaf',
                                     'authority_id' => 'http://viaf.org/viaf/164434840 ')
    row = classifier([a, b]).classify(a)
    expect(row['categories'].split(';')).to include('shared_authority_id', 'unlinked', 'entity_id_copy')
  end
end
