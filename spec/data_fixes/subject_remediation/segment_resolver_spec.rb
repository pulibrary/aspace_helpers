# frozen_string_literal: true

require_relative '../../../data_fixes/subject_remediation/lcsh_reconciliation/segment_resolver'

# The index fixture mirrors real records confirmed against id.loc.gov: every one of
# these labels genuinely matches both a heading record and a subdivision record,
# which is what makes position-aware selection necessary.
RSpec.describe SegmentResolver do
  def entry(tag:, type:, uri:, **opts)
    { 'marc_tag' => tag, 'term_type' => type, 'uri' => "http://id.loc.gov/authorities/subjects/#{uri}",
      'label' => opts.fetch(:label, uri), 'relation' => opts.fetch(:relation, 'authorized'),
      'subdivide_geo' => opts.fetch(:geo, false), 'deprecated' => false }
  end

  let(:index) do
    {
      'diaries' => [
        entry(tag: '150', type: 'topical', uri: 'sh85037601', label: 'Diaries'),
        entry(tag: '185', type: 'genre_form', uri: 'sh99001602', label: 'Diaries'),
        entry(tag: '180', type: 'topical', uri: 'sh99003016', label: 'Diaries')
      ],
      'photographs' => [
        entry(tag: '150', type: 'topical', uri: 'sh85101195', label: 'Photographs'),
        entry(tag: '155', type: 'genre_form', uri: 'gf2017027249', label: 'Photographs'),
        entry(tag: '185', type: 'genre_form', uri: 'sh99001240', label: 'Photographs')
      ],
      '20th century' => [entry(tag: '182', type: 'temporal', uri: 'sh2002012476', label: '20th century')],
      'football players' => [entry(tag: '150', type: 'topical', uri: 'sh85050420', label: 'Football players', geo: true)],
      'illegal aliens' => [
        entry(tag: '150', type: 'topical', uri: 'sh2016000739', label: 'Illegal immigration', relation: 'earlier')
      ],
      'history' => [
        entry(tag: '150', type: 'topical', uri: 'sh85061212', label: 'History'),
        entry(tag: '180', type: 'topical', uri: 'sh99005024', label: 'History')
      ]
    }
  end

  describe 'position-aware disambiguation' do
    it 'prefers the heading record in the first position' do
      result = described_class.resolve('Diaries', 0, index: index)
      expect(result.marc_tag).to eq('150')
    end

    it 'prefers the subdivision record in a later position' do
      result = described_class.resolve('Diaries', 2, index: index)
      expect(result.marc_tag).to eq('185')
      expect(result.term_type).to eq('genre_form')
    end

    it 'flags a subdivision whose valid candidates disagree ($v genre_form vs $x topical)' do
      expect(described_class.resolve('Diaries', 2, index: index).ambiguous).to be(true)
    end

    it 'does not flag a main term whose only heading record is unambiguous' do
      # "Diaries" also matches 185 and 180 records, but neither applies in slot 0.
      expect(described_class.resolve('Diaries', 0, index: index).ambiguous).to be(false)
    end

    it 'does not flag a segment with a single unambiguous type' do
      expect(described_class.resolve('20th century', 3, index: index).ambiguous).to be(false)
    end
  end

  describe 'cataloguer decisions' do
    # A decision is stored per segment but is made about one kind of position. In the
    # fixture, "Diaries" has a 185 genre_form subdivision record but no 155 heading.
    let(:decisions) { { 'diaries' => 'genre_form' } }

    it 'applies a decision in a position where LC has a record of that type' do
      result = described_class.resolve('Diaries', 2, index: index, decisions: decisions)
      expect(result.term_type).to eq('genre_form')
      expect(result.marc_tag).to eq('185')
      expect(result.ambiguous).to be(false)
    end

    it 'does not borrow a subdivision record to honour a decision in the main heading' do
      # Production 2026-10-09: a genre_form decision for "Exhibitions" made a standalone
      # "Exhibitions" heading genre_form via the 185 subdivision record (21 records).
      result = described_class.resolve('Diaries', 0, index: index, decisions: decisions)
      expect(result.term_type).to eq('topical')
      expect(result.marc_tag).to eq('150')
    end

    it 'still applies a decision in the main heading when LC has a heading of that type' do
      result = described_class.resolve('Photographs', 0, index: index, decisions: { 'photographs' => 'genre_form' })
      expect(result.term_type).to eq('genre_form')
      expect(result.marc_tag).to eq('155')
    end
  end

  describe 'existing term_type as a tie-breaker' do
    it 'keeps genre_form rather than retyping to topical' do
      result = described_class.resolve('Photographs', 0, index: index, prefer_type: 'genre_form')
      expect(result.term_type).to eq('genre_form')
      expect(result.marc_tag).to eq('155')
    end

    it 'still prefers the heading record when no hint is given' do
      expect(described_class.resolve('Photographs', 0, index: index).marc_tag).to eq('150')
    end

    it 'ignores a hint that no record supports' do
      result = described_class.resolve('20th century', 1, index: index, prefer_type: 'geographic')
      expect(result.term_type).to eq('temporal')
    end
  end

  describe 'trailing periods' do
    it 'resolves a segment carrying an import-artifact period' do
      expect(described_class.resolve('Diaries.', 0, index: index).marc_tag).to eq('150')
    end
  end

  describe 'LCNAF fallback' do
    let(:lcnaf) { { 'new jersey' => { 'uri' => 'http://id.loc.gov/authorities/names/n80046086', 'label' => 'New Jersey' } } }

    it 'types a name-authority geographic match as geographic' do
      result = described_class.resolve('New Jersey', 1, index: index, lcnaf: lcnaf)
      expect(result.term_type).to eq('geographic')
      expect(result.origin).to eq('lcnaf')
    end

    it 'prefers LCSH over LCNAF when both could match' do
      expect(described_class.resolve('History', 1, index: index, lcnaf: lcnaf).origin).to eq('lcsh')
    end

    # The label endpoint matches variant labels too, and returns the first of several
    # concepts sharing a label -- asking for "Chiapas", a Mexican state, really does
    # come back with the uniform title "Creacion literaria (Tuxtla Gutierrez, Mexico)".
    # Trusting those produced 185 spurious should_be_agent verdicts.
    it 'discards a mismatched LCNAF label rather than trusting it' do
      loose = { 'chiapas' => { 'uri' => 'http://id.loc.gov/authorities/names/n88123456',
                               'label' => 'Creacion literaria (Tuxtla Gutierrez, Mexico)',
                               'marc_tag' => '130' } }
      result = described_class.resolve('Chiapas', 2, index: index, lcnaf: loose)
      expect(result).not_to be_resolved
      expect(result.origin).to eq('unresolved')
      expect(result.marc_tag).to be_nil
    end

    it 'types a personal name from its 1XX tag rather than assuming geographic' do
      # "Atwood, Margaret, 1939-" is a real LCNAF record; assuming every LCNAF hit is
      # a place typed a novelist as geographic.
      names = { 'atwood, margaret, 1939-' => { 'uri' => 'http://id.loc.gov/authorities/names/n79007225',
                                               'label' => 'Atwood, Margaret, 1939-', 'marc_tag' => '100' } }
      result = described_class.resolve('Atwood, Margaret, 1939-', 0, index: index, lcnaf: names)
      expect(result.marc_tag).to eq('100')
      expect(result.term_type).to be_nil
    end

    it 'still types a geographic name as geographic' do
      places = { 'new jersey' => { 'uri' => 'http://id.loc.gov/authorities/names/n80046086',
                                   'label' => 'New Jersey', 'marc_tag' => '151' } }
      expect(described_class.resolve('New Jersey', 1, index: index, lcnaf: places).term_type).to eq('geographic')
    end

    it 'accepts an LCNAF match whose label is the one we asked for' do
      result = described_class.resolve('New Jersey', 1, index: index, lcnaf: lcnaf)
      expect(result.relation).to eq('authorized')
      expect(result.needs_relabel?).to be(false)
    end
  end

  describe 'Getty AAT fallback' do
    let(:aat) do
      { 'estate records' => [{ 'uri' => 'http://vocab.getty.edu/aat/300113285',
                               'label' => 'estate records', 'facet' => 'Objects',
                               'term_type' => 'genre_form', 'relation' => 'preferred' }],
        'theory' => [{ 'uri' => 'http://vocab.getty.edu/aat/300055880',
                       'label' => 'theory', 'facet' => 'Associated Concepts',
                       'term_type' => 'topical', 'relation' => 'preferred' }] }
    end

    it 'resolves a document type LCSH does not carry' do
      result = described_class.resolve('Estate records', 2, index: index, aat: aat)
      expect(result.term_type).to eq('genre_form')
      expect(result.origin).to eq('aat')
      expect(result.authority_uri).to eq('http://vocab.getty.edu/aat/300113285')
    end

    it 'types by AAT facet rather than assuming genre_form' do
      # "Theory" is an Associated Concept, not an Objects-facet document type.
      expect(described_class.resolve('Theory', 2, index: index, aat: aat).term_type).to eq('topical')
    end

    it 'prefers LCSH over AAT when both could match' do
      both = aat.merge('history' => [{ 'uri' => 'x', 'label' => 'history', 'facet' => 'Objects',
                                       'term_type' => 'genre_form', 'relation' => 'preferred' }])
      expect(described_class.resolve('History', 1, index: index, aat: both).origin).to eq('lcsh')
    end
  end

  describe 'chronological pattern fallback' do
    it 'types a bare date range as temporal when nothing matched' do
      result = described_class.resolve('1941-1944', 3, index: index)
      expect(result.term_type).to eq('temporal')
      expect(result.origin).to eq('pattern')
    end

    # Decision 2026-10-09: a named period ending in a date is a chronological
    # subdivision ($y) when it follows the main heading. LC establishes most of these
    # only under particular headings, so the authority file alone never resolves them.
    it 'types a named period with dates as temporal in a subdivision' do
      ['Civil War, 1861-1865', 'Revolution, 1775-1783', 'Colonial period, ca. 1600-1775',
       'Middle Ages, 600-1500', 'Siege, 1781', 'German occupation, 1940-1945', '17th-18th centuries',
       'Occupation, 1941-1944.'].each do |segment|
        result = described_class.resolve(segment, 2, index: index)
        expect(result.term_type).to eq('temporal'), segment
        expect(result.origin).to eq('period_pattern')
      end
    end

    it 'leaves a dated main heading alone' do
      expect(described_class.resolve('Civil War, 1861-1865', 0, index: index)).not_to be_resolved
    end

    it 'does not take a number that is not a date' do
      expect(described_class.resolve('Apollo 11', 1, index: index)).not_to be_resolved
    end
  end

  describe '#needs_relabel?' do
    it 'is true when LC has since changed the heading' do
      result = described_class.resolve('Illegal aliens', 0, index: index)
      expect(result.needs_relabel?).to be(true)
      expect(result.authorized_label).to eq('Illegal immigration')
    end

    it 'is false when our form is already the authorized one' do
      expect(described_class.resolve('Football players', 0, index: index).needs_relabel?).to be(false)
    end
  end

  it 'reports an unresolvable segment rather than guessing' do
    result = described_class.resolve('Wholly Invented Term', 1, index: index)
    expect(result).not_to be_resolved
    expect(result.origin).to eq('unresolved')
  end
end
