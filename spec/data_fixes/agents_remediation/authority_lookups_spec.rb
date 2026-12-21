# frozen_string_literal: true

require_relative '../../../data_fixes/agents_remediation/lcnaf_reconciliation/viaf_lookup'
require_relative '../../../data_fixes/agents_remediation/lcnaf_reconciliation/lc_names'
require_relative '../../../data_fixes/agents_remediation/lcnaf_reconciliation/wikidata_lookup'

RSpec.describe ViafLookup do
  describe '.viaf_id' do
    it 'normalizes the malformed forms found on production' do
      expect(described_class.viaf_id(' http://viaf.org/viaf/19803347')).to eq('19803347')
      expect(described_class.viaf_id('https://viaf.org/viaf/48169463/#Coole,_Benjamin,_-1717')).to eq('48169463')
      expect(described_class.viaf_id('viaf.org/viaf/84181985')).to eq('84181985')
      expect(described_class.viaf_id('https://viaf.org/278397394')).to eq('278397394')
      expect(described_class.viaf_id('http://viaf.org/viaf/164434840 ')).to eq('164434840')
      expect(described_class.viaf_id('https://viaf.org/en/viaf/34497340')).to eq('34497340')
      expect(described_class.viaf_id('http://viaf.org/viaf/1532159234371003371409')).to eq('1532159234371003371409')
    end

    it 'refuses a pasted search URL' do
      expect(described_class.viaf_id('https://viaf.org/viaf/search?query=local.names+all+%22James%22')).to be_nil
    end
  end
end

RSpec.describe WikidataLookup do
  it 'collects LC ids, ISNIs and items per VIAF id, and records misses as nil' do
    json = { 'results' => { 'bindings' => [
      { 'viaf' => { 'value' => '54167307' }, 'item' => { 'value' => 'http://www.wikidata.org/entity/Q328494' },
        'lccn' => { 'value' => 'n50013294' }, 'isni' => { 'value' => '0000 0001 0902 0460' } }
    ] } }
    out = described_class.parse(json, %w[54167307 999])
    expect(out['54167307']).to eq('wikidata' => ['Q328494'], 'lc' => ['n50013294'], 'isni' => ['0000000109020460'])
    expect(out).to have_key('999')
    expect(out['999']).to be_nil
  end
end

RSpec.describe LcNames do
  it 'extracts an LCCN from the forms in our data' do
    expect(described_class.lccn('http://id.loc.gov/authorities/names/n79021164')).to eq('n79021164')
    expect(described_class.lccn('n 79021164')).to eq('n79021164')
    expect(described_class.lccn('https://viaf.org/viaf/54167307')).to be_nil
  end

  it 'parses a MADS record, including the ISNI and Wikidata links' do
    graph = [{ '@id' => 'http://id.loc.gov/authorities/names/n50013294',
               '@type' => ['http://www.loc.gov/mads/rdf/v1#PersonalName', 'http://www.loc.gov/mads/rdf/v1#Authority'],
               'http://www.loc.gov/mads/rdf/v1#authoritativeLabel' => [{ '@value' => 'Smith, Logan Pearsall, 1865-1946' }],
               'http://id.loc.gov/ontologies/bflc/marcKey' => [{ '@value' => '1001 $aSmith, Logan Pearsall,$d1865-1946' }],
               'http://www.loc.gov/mads/rdf/v1#isMemberOfMADSCollection' => [
                 { '@id' => 'http://id.loc.gov/authorities/names/collection_NamesAuthorizedHeadings' }
               ],
               'http://www.loc.gov/mads/rdf/v1#identifiesRWO' => [{ '@id' => 'https://isni.org/isni/0000000109020460' }],
               'http://www.loc.gov/mads/rdf/v1#hasCloseExternalAuthority' => [
                 { '@id' => 'http://www.wikidata.org/entity/Q328494' }, { '@id' => 'http://id.worldcat.org/fast/4061' }
               ] }]
    record = described_class.parse_record('n50013294', graph)
    expect(record).to include('status' => 'found', 'label' => 'Smith, Logan Pearsall, 1865-1946',
                              'deprecated' => false, 'undifferentiated' => false,
                              'isni' => ['0000000109020460'], 'wikidata' => ['Q328494'])
    expect(described_class.marc_tag(record)).to eq('100')
  end
end

RSpec.describe LcNames, '.parse_record with variant keys' do
  it 'takes the 1XX marcKey when variants are listed first' do
    graph = [{ '@id' => 'http://id.loc.gov/authorities/names/n50013294', '@type' => [],
               'http://id.loc.gov/ontologies/bflc/marcKey' => [{ '@value' => '4001 $aSmith, L. Pearsall' },
                                                               { '@value' => '1001 $aSmith, Logan Pearsall,$d1865-1946' }] }]
    expect(described_class.parse_record('n50013294', graph)['marc_key']).to start_with('1001')
  end
end
