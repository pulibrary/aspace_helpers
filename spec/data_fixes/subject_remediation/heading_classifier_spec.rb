# frozen_string_literal: true

require_relative '../../../data_fixes/subject_remediation/lcsh_reconciliation/heading_classifier'
require_relative '../../../data_fixes/subject_remediation/lcsh_reconciliation/subject_export'

RSpec.describe HeadingClassifier do
  def entry(tag:, type:, uri:, **opts)
    { 'marc_tag' => tag, 'term_type' => type, 'uri' => "http://id.loc.gov/authorities/subjects/#{uri}",
      'label' => opts.fetch(:label, uri), 'relation' => opts.fetch(:relation, 'authorized'),
      'subdivide_geo' => opts.fetch(:geo, false), 'deprecated' => false }
  end

  def subject(uri:, terms:, source: 'lcsh')
    SubjectExport::Subject.new(uri: uri, title: terms.map { |t| t[:term] }.join('--'),
                               source: source, authority_id: nil, used: ['/repositories/4'], terms: terms)
  end

  let(:index) do
    {
      'football players' => [entry(tag: '150', type: 'topical', uri: 'sh85050420', label: 'Football players', geo: true)],
      'college students' => [entry(tag: '150', type: 'topical', uri: 'sh85028328', label: 'College students', geo: true)],
      'history' => [entry(tag: '180', type: 'topical', uri: 'sh99005024', label: 'History')],
      '19th century' => [entry(tag: '182', type: 'temporal', uri: 'sh2002012475', label: '19th century')],
      'sources' => [entry(tag: '185', type: 'genre_form', uri: 'sh2002012007', label: 'Sources')],
      'illegal aliens' => [entry(tag: '150', type: 'topical', uri: 'sh2016000739', label: 'Illegal immigration', relation: 'earlier')],
      'mathematics' => [entry(tag: '150', type: 'topical', uri: 'sh85082139', label: 'Mathematics', geo: false)],
      'illustrators--united states' => [entry(tag: '150', type: 'topical', uri: 'sh2001004474', label: 'Illustrators--United States')],
      'illustrators' => [entry(tag: '150', type: 'topical', uri: 'sh85064330', label: 'Illustrators', geo: true)],
      'united states' => [entry(tag: '151', type: 'geographic', uri: 'sh85140352', label: 'United States')]
    }
  end

  let(:geo_index) do
    index.merge(
      'china' => [entry(tag: '151', type: 'geographic', uri: 'sh85024102', label: 'China', geo: false)],
      'foreign relations' => [entry(tag: '180', type: 'topical', uri: 'sh99005093', label: 'Foreign relations')],
      'japan' => [entry(tag: '151', type: 'geographic', uri: 'sh85069329', label: 'Japan', geo: false)]
    )
  end

  let(:lcnaf) do
    {
      'new jersey' => { 'uri' => 'http://id.loc.gov/authorities/names/n80046086', 'label' => 'New Jersey' },
      'princeton' => { 'uri' => 'http://id.loc.gov/authorities/names/n79041954', 'label' => 'Princeton' }
    }
  end

  describe 'the stringy heading this project exists to fix' do
    let(:verdict) do
      # /subjects/16 in the real data, stored as one topical term.
      record = subject(uri: '/subjects/16',
                       terms: [{ term: 'Football players -- New Jersey -- Princeton.', term_type: 'topical' }])
      described_class.classify(record, index: index, lcnaf: lcnaf)
    end

    it 'is recognized as stringy' do
      expect(verdict.subject).to be_stringy
    end

    it 'splits it into correctly typed terms' do
      expect(verdict.proposed_terms).to eq([
                                             { term: 'Football players', term_type: 'topical' },
                                             { term: 'New Jersey', term_type: 'geographic' },
                                             { term: 'Princeton', term_type: 'geographic' }
                                           ])
    end

    it 'is safe to apply automatically even though the whole string is not established' do
      expect(verdict.tier).to eq(HeadingClassifier::TIER_AUTO)
      expect(verdict.category).to eq('validly_constructed')
    end
  end

  it 'records the authority URI when the whole heading IS established' do
    record = subject(uri: '/subjects/900',
                     terms: [{ term: 'Illustrators -- United States.', term_type: 'topical' }])
    verdict = described_class.classify(record, index: index, lcnaf: lcnaf)
    expect(verdict.category).to eq('established_heading')
    expect(verdict.established_uri).to eq('http://id.loc.gov/authorities/subjects/sh2001004474')
  end

  describe 'indirect geographic subdivision' do
    # "New Jersey--Princeton" is correct LCSH; the local place has no authority record
    # under its bare name, so it can only be inferred -- and must be corroborated.
    let(:places) { { 'princeton' => true, 'election' => false } }

    it 'accepts a corroborated place and does not flag it for review' do
      record = subject(uri: '/subjects/16',
                       terms: [{ term: 'Football players -- New Jersey -- Princeton', term_type: 'topical' }])
      verdict = described_class.classify(record, index: index, lcnaf: lcnaf, geographic_names: places)
      expect(verdict.proposed_terms.map { |t| t[:term_type] }).to eq(%w[topical geographic geographic])
      expect(verdict.tier).to eq(HeadingClassifier::TIER_AUTO)
    end

    it 'refuses to type an uncorroborated segment as a place' do
      # "Election" is a topical subdivision, not a place, and appears 35 times after
      # a place name. Without corroboration the rule would have typed it geographic.
      record = subject(uri: '/subjects/500',
                       terms: [{ term: 'Football players -- New Jersey -- Election', term_type: 'topical' }])
      verdict = described_class.classify(record, index: index, lcnaf: lcnaf, geographic_names: places)
      expect(verdict.tier).to eq(HeadingClassifier::TIER_REPORT)
      expect(verdict.category).to eq('unmatchable_segment')
    end

    it 'makes no inference when no corroboration is supplied at all' do
      # Bordentown is a real place but absent from both fixtures, so with no
      # placehood evidence the segment must stay unresolved rather than be guessed.
      record = subject(uri: '/subjects/501',
                       terms: [{ term: 'Football players -- New Jersey -- Bordentown', term_type: 'topical' }])
      verdict = described_class.classify(record, index: index, lcnaf: lcnaf)
      expect(verdict.tier).to eq(HeadingClassifier::TIER_REPORT)
      expect(verdict.category).to eq('unmatchable_segment')
    end
  end

  describe 'issue 2: headings that do not validate' do
    it 'reports a superseded form rather than silently rewriting it' do
      record = subject(uri: '/subjects/703',
                       terms: [{ term: 'Illegal aliens -- History', term_type: 'topical' }])
      verdict = described_class.classify(record, index: index, lcnaf: lcnaf)
      expect(verdict.tier).to eq(HeadingClassifier::TIER_REPORT)
      expect(verdict.category).to eq('superseded_form')
      expect(verdict.notes.join).to include('Illegal immigration')
    end

    it 'routes a personal-name segment to should_be_agent, not unmatchable' do
      names = lcnaf.merge('atwood, margaret, 1939-' => {
                            'uri' => 'http://id.loc.gov/authorities/names/n79007225',
                            'label' => 'Atwood, Margaret, 1939-', 'marc_tag' => '100'
                          })
      record = subject(uri: '/subjects/20344',
                       terms: [{ term: 'Atwood, Margaret, 1939- -- Friends and associates', term_type: 'topical' }])
      verdict = described_class.classify(record, index: index, lcnaf: names)
      expect(verdict.category).to eq('should_be_agent')
    end

    it 'does NOT flag an agent when the name is not the main term' do
      # "Geologists--New York (State)--Clinton": Clinton is a place here, but a person
      # is also called Clinton. The name says nothing about what the heading is.
      names = lcnaf.merge('clinton' => { 'uri' => 'http://id.loc.gov/authorities/names/n79021999',
                                         'label' => 'Clinton', 'marc_tag' => '100' })
      record = subject(uri: '/subjects/700',
                       terms: [{ term: 'Football players -- New Jersey -- Clinton', term_type: 'topical' }])
      verdict = described_class.classify(record, index: index, lcnaf: names)
      expect(verdict.category).not_to eq('should_be_agent')
    end

    it 'does NOT flag a named structure established in LCSH' do
      # "Parthenon (Athens, Greece)" carries a 110 corporate tag because that is the
      # form of the heading, but LC files it in the SUBJECTS authority file.
      structures = index.merge('parthenon (athens, greece)' => [
                                 entry(tag: '110', type: nil, uri: 'sh85098101',
                                       label: 'Parthenon (Athens, Greece)')
                               ])
      record = subject(uri: '/subjects/800',
                       terms: [{ term: 'Parthenon (Athens, Greece)', term_type: 'topical' }])
      verdict = described_class.classify(record, index: structures, lcnaf: lcnaf)
      expect(verdict.category).not_to eq('should_be_agent')
      expect(verdict.proposed_terms.first[:term_type]).to eq('topical')
    end

    it 'does NOT flag a work, even though its heading is built on a corporate body' do
      works = lcnaf.merge('india. constitution' => {
                            'uri' => 'http://id.loc.gov/authorities/names/n80126793',
                            'label' => 'India. Constitution', 'marc_tag' => '110',
                            'name_title' => true
                          })
      record = subject(uri: '/subjects/801', terms: [{ term: 'India. Constitution', term_type: 'topical' }])
      verdict = described_class.classify(record, index: index, lcnaf: works)
      expect(verdict.category).not_to eq('should_be_agent')
    end

    it 'does NOT flag a legendary character, deity or vessel' do
      odd = lcnaf.merge(
        'faust (legendary character)' => { 'uri' => 'http://id.loc.gov/authorities/names/n79055709',
                                           'label' => 'Faust (Legendary character)', 'marc_tag' => '100' },
        'delaware (ship)' => { 'uri' => 'http://id.loc.gov/authorities/names/n85123456',
                               'label' => 'Delaware (Ship)', 'marc_tag' => '110' }
      )
      ['Faust (Legendary character)', 'Delaware (Ship)'].each do |term|
        record = subject(uri: '/subjects/810', terms: [{ term: term, term_type: 'topical' }])
        verdict = described_class.classify(record, index: index, lcnaf: odd)
        expect(verdict.category).not_to eq('should_be_agent')
      end
    end

    it 'prefers a confirmed place over a bare-word personal name match' do
      # "Washington" matches a person, but it is a place in our data.
      names = lcnaf.merge('washington' => { 'uri' => 'http://id.loc.gov/authorities/names/n79089957',
                                            'label' => 'Washington', 'marc_tag' => '100' })
      record = subject(uri: '/subjects/2732', terms: [{ term: 'Washington', term_type: 'geographic' }])
      verdict = described_class.classify(record, index: index, lcnaf: names,
                                                 geographic_names: { 'washington' => true })
      expect(verdict.category).not_to eq('should_be_agent')
    end

    it 'still flags a genuine personal name as main term' do
      people = lcnaf.merge('huidobro, vicente, 1893-1948' => {
                             'uri' => 'http://id.loc.gov/authorities/names/n50038166',
                             'label' => 'Huidobro, Vicente, 1893-1948', 'marc_tag' => '100'
                           })
      record = subject(uri: '/subjects/802',
                       terms: [{ term: 'Huidobro, Vicente, 1893-1948', term_type: 'topical' }])
      verdict = described_class.classify(record, index: index, lcnaf: people)
      expect(verdict.category).to eq('should_be_agent')
    end

    it 'reports an unmatchable segment' do
      record = subject(uri: '/subjects/999',
                       terms: [{ term: 'Football players -- Wholly Invented Term', term_type: 'topical' }])
      verdict = described_class.classify(record, index: index, lcnaf: lcnaf)
      expect(verdict.tier).to eq(HeadingClassifier::TIER_REPORT)
      expect(verdict.category).to eq('unmatchable_segment')
    end

    it 'does not flag a place subdivision under a GEOGRAPHIC main term' do
      # "China--Foreign relations--Japan" is textbook LCSH. SubdivideGeographically
      # governs topical headings; it says nothing about a heading whose main term is
      # itself a place.
      record = subject(uri: '/subjects/1200',
                       terms: [{ term: 'China -- Foreign relations -- Japan', term_type: 'geographic' }])
      verdict = described_class.classify(record, index: geo_index, lcnaf: lcnaf)
      expect(verdict.category).not_to eq('geographic_subdivision_not_permitted')
    end

    it 'flags a geographic subdivision under a heading LC forbids subdividing by place' do
      record = subject(uri: '/subjects/1000',
                       terms: [{ term: 'Mathematics -- New Jersey', term_type: 'topical' }])
      verdict = described_class.classify(record, index: index, lcnaf: lcnaf)
      expect(verdict.tier).to eq(HeadingClassifier::TIER_REVIEW)
      expect(verdict.category).to eq('geographic_subdivision_not_permitted')
    end

    it 'does not apply the LCSH place-subdivision rule to an AAT record' do
      # Decision 2026-10-09: SubdivideGeographically is an LCSH rule; an AAT genre term
      # followed by a place ("Diplomatic documents--China") is not held to it.
      record = subject(uri: '/subjects/11975', source: 'aat',
                       terms: [{ term: 'Mathematics -- New Jersey', term_type: 'genre_form' }])
      verdict = described_class.classify(record, index: index, lcnaf: lcnaf)
      expect(verdict.category).not_to eq('geographic_subdivision_not_permitted')
      expect(verdict.proposed_terms.map { |t| t[:term_type] }).to eq(%w[genre_form geographic])
    end

    it 'does not apply it to an ICPSR record either' do
      record = subject(uri: '/subjects/7380', source: 'icpsr',
                       terms: [{ term: 'Mathematics -- New Jersey', term_type: 'topical' }])
      verdict = described_class.classify(record, index: index, lcnaf: lcnaf)
      expect(verdict.category).not_to eq('geographic_subdivision_not_permitted')
    end
  end

  describe 'one-word personal names in LCNAF' do
    # "Kashmir" (a place) and "Hare Krishna" were converted to personal-name agents on
    # 2026-10-09 because LCNAF holds a 100 0 $a under each word. Socrates matches the
    # same way and is a person -- so these go to a person, never straight to conversion.
    def lcnaf_person(label)
      { 'uri' => "http://id.loc.gov/authorities/names/n#{label.hash.abs}", 'label' => label, 'marc_tag' => '100' }
    end

    it 'sends a bare one-word personal name to review, not to agent conversion' do
      record = subject(uri: '/subjects/7490', terms: [{ term: 'Kashmir', term_type: 'geographic' }])
      verdict = described_class.classify(record, index: {}, lcnaf: { 'kashmir' => lcnaf_person('Kashmir') })
      expect(verdict.tier).to eq(HeadingClassifier::TIER_REVIEW)
      expect(verdict.category).to eq('possible_agent')
    end

    it 'leaves a name a cataloguer has ruled is not an agent as the subject it is' do
      # Decision 2026-10-09: Kashmir and Hare Krishna are subjects (not_agents.csv).
      record = subject(uri: '/subjects/20542', source: 'local', terms: [{ term: 'Kashmir', term_type: 'geographic' }])
      verdict = described_class.classify(record, index: {}, lcnaf: { 'kashmir' => lcnaf_person('Kashmir') },
                                                 not_agents: Set['kashmir'])
      expect(verdict.tier).to eq(HeadingClassifier::TIER_NO_CHANGE)
      expect(verdict.proposed_terms).to eq([{ term: 'Kashmir', term_type: 'geographic' }])
    end

    it 'still converts a full personal name with dates' do
      record = subject(uri: '/subjects/3627', terms: [{ term: 'Roosevelt, Theodore, 1858-1919', term_type: 'topical' }])
      verdict = described_class.classify(record, index: {},
                                                 lcnaf: { 'roosevelt, theodore, 1858-1919' => lcnaf_person('Roosevelt, Theodore, 1858-1919') })
      expect(verdict.category).to eq('should_be_agent')
    end
  end

  describe 'LC variant forms on AAT records' do
    # Decision 2026-10-09: LC's see-references do not apply to an AAT term. "Scrapbooks"
    # is AAT's own preferred term even though LC lists it under "Albums (Books)".
    let(:variant_index) do
      index.merge('scrapbooks' => [entry(tag: '155', type: 'genre_form', uri: 'gf2014026048',
                                         label: 'Albums (Books)', relation: 'variant')])
    end

    it 'does not report an AAT main heading as an LC variant, and keeps its wording' do
      record = subject(uri: '/subjects/12001', source: 'aat',
                       terms: [{ term: 'Scrapbooks', term_type: 'genre_form' }, { term: '19th century', term_type: 'temporal' }])
      verdict = described_class.classify(record, index: variant_index, lcnaf: lcnaf)
      expect(verdict.category).not_to eq('variant_form')
      expect(verdict.proposed_terms.first[:term]).to eq('Scrapbooks')
    end

    it 'still reports the same heading on an LCSH record' do
      record = subject(uri: '/subjects/12002', source: 'lcsh',
                       terms: [{ term: 'Scrapbooks', term_type: 'genre_form' }])
      verdict = described_class.classify(record, index: variant_index, lcnaf: lcnaf)
      expect(verdict.category).to eq('variant_form')
    end

    it 'treats an ICPSR record the same way' do
      record = subject(uri: '/subjects/7374', source: 'icpsr',
                       terms: [{ term: 'Scrapbooks', term_type: 'genre_form' }])
      verdict = described_class.classify(record, index: variant_index, lcnaf: lcnaf)
      expect(verdict.category).not_to eq('variant_form')
    end

    it 'leaves an AAT or ICPSR record with a term LC cannot confirm as it is, outside tier 3' do
      %w[aat icpsr rbgenr].each do |source|
        record = subject(uri: '/subjects/7381', source: source,
                         terms: [{ term: 'Household composition -- Wholly Invented Term', term_type: 'topical' }])
        verdict = described_class.classify(record, index: index, lcnaf: lcnaf)
        expect(verdict.tier).to eq(HeadingClassifier::TIER_NO_CHANGE), source
        expect(verdict.category).to eq('non_lc_thesaurus_term')
        expect(verdict.proposed_terms).to eq(verdict.current_terms)
      end
    end

    it 'still reports such a record from a local source as unmatchable' do
      record = subject(uri: '/subjects/12005', source: 'local',
                       terms: [{ term: 'Household composition -- Wholly Invented Term', term_type: 'topical' }])
      verdict = described_class.classify(record, index: index, lcnaf: lcnaf)
      expect(verdict.category).to eq('unmatchable_segment')
    end

    it 'does not extend the exemption to local-source records' do
      record = subject(uri: '/subjects/12004', source: 'local',
                       terms: [{ term: 'Scrapbooks', term_type: 'genre_form' }])
      verdict = described_class.classify(record, index: variant_index, lcnaf: lcnaf)
      expect(verdict.category).to eq('variant_form')
    end

    it 'still reports an AAT record whose SUBDIVISION matched an LC variant' do
      # A subdivision match supplies the type too, and is often coincidental.
      record = subject(uri: '/subjects/12003', source: 'aat',
                       terms: [{ term: 'Illustrators', term_type: 'genre_form' }, { term: 'Scrapbooks', term_type: 'genre_form' }])
      verdict = described_class.classify(record, index: variant_index, lcnaf: lcnaf)
      expect(verdict.category).to eq('variant_form')
    end
  end

  describe 'AAT genre terms' do
    # Production 2026-10-09 retyped 332 AAT genre terms topical ("Photogravures",
    # "Cabinet photographs") because LC holds the word only as a 150 topic.
    let(:aat_index) do
      index.merge('photogravures' => [entry(tag: '150', type: 'topical', uri: 'sh85101134', label: 'Photogravures')])
    end

    it 'keeps genre_form on the main term of an AAT record when LC has only a topic' do
      record = subject(uri: '/subjects/10758', source: 'aat',
                       terms: [{ term: 'Photogravures', term_type: 'genre_form' }])
      verdict = described_class.classify(record, index: aat_index, lcnaf: lcnaf)
      expect(verdict.proposed_terms.first[:term_type]).to eq('genre_form')
      expect(verdict.tier).to eq(HeadingClassifier::TIER_NO_CHANGE)
    end

    it 'keeps it when splitting an AAT run-on heading' do
      record = subject(uri: '/subjects/10759', source: 'aat',
                       terms: [{ term: 'Photogravures -- 19th century.', term_type: 'genre_form' }])
      verdict = described_class.classify(record, index: aat_index, lcnaf: lcnaf)
      expect(verdict.proposed_terms.map { |t| t[:term_type] }).to eq(%w[genre_form temporal])
    end

    it 'keeps an occupation main term occupation, whatever the source' do
      # LC has no occupation type; /subjects/12510 "Mathematicians" went topical on 2026-10-09.
      aat_index_with_people = aat_index.merge(
        'mathematicians' => [entry(tag: '150', type: 'topical', uri: 'sh85082128', label: 'Mathematicians', geo: true)]
      )
      record = subject(uri: '/subjects/12510', source: 'lcsh',
                       terms: [{ term: 'Mathematicians -- New Jersey', term_type: 'occupation' }])
      verdict = described_class.classify(record, index: aat_index_with_people, lcnaf: lcnaf)
      expect(verdict.proposed_terms.map { |t| t[:term_type] }).to eq(%w[occupation geographic])
    end

    it 'still follows LC for an LCSH record' do
      record = subject(uri: '/subjects/10760', source: 'lcsh',
                       terms: [{ term: 'Photogravures', term_type: 'genre_form' }])
      verdict = described_class.classify(record, index: aat_index, lcnaf: lcnaf)
      expect(verdict.proposed_terms.first[:term_type]).to eq('topical')
    end
  end

  describe 'records that are already correct' do
    it 'proposes no change' do
      record = subject(uri: '/subjects/2000', terms: [
                         { term: 'Football players', term_type: 'topical' },
                         { term: 'New Jersey', term_type: 'geographic' }
                       ])
      verdict = described_class.classify(record, index: index, lcnaf: lcnaf)
      expect(verdict.tier).to eq(HeadingClassifier::TIER_NO_CHANGE)
      expect(verdict).not_to be_changed
    end

    it 'corrects a mis-typed subdivision left by an earlier remediation round' do
      # /subjects/76: the earlier pass typed the geographic subdivisions as topical.
      record = subject(uri: '/subjects/76', terms: [
                         { term: 'College students', term_type: 'topical' },
                         { term: 'New Jersey', term_type: 'topical' },
                         { term: 'Princeton', term_type: 'topical' }
                       ])
      verdict = described_class.classify(record, index: index, lcnaf: lcnaf)
      expect(verdict.tier).to eq(HeadingClassifier::TIER_AUTO)
      expect(verdict.proposed_terms.map { |t| t[:term_type] }).to eq(%w[topical geographic geographic])
    end
  end

  describe '.source_mismatch' do
    it 'notices an LCSH heading filed under a non-LC source' do
      record = subject(uri: '/subjects/3000', source: 'aat',
                       terms: [{ term: 'Football players -- New Jersey', term_type: 'topical' }])
      verdict = described_class.classify(record, index: index, lcnaf: lcnaf)
      expect(described_class.source_mismatch(verdict)).to include('resolves in LCSH')
    end

    it 'is quiet when the source agrees' do
      record = subject(uri: '/subjects/3001', source: 'lcsh',
                       terms: [{ term: 'Football players -- New Jersey', term_type: 'topical' }])
      verdict = described_class.classify(record, index: index, lcnaf: lcnaf)
      expect(described_class.source_mismatch(verdict)).to be_nil
    end
  end
end
