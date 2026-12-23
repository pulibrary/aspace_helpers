# frozen_string_literal: true

require_relative '../../../data_fixes/subject_remediation/lcsh_reconciliation/duplicate_detector'

# Fixtures are real duplicate groups found on staging.
RSpec.describe DuplicateDetector do
  def record(uri, terms, usage: 1, authority_id: nil, changed: false, source: nil, lc_valid: false)
    described_class::Record.new(
      uri: uri,
      terms: terms.map { |term, type| { term: term, term_type: type } },
      usage: usage, authority_id: authority_id, changed: changed,
      source: source, lc_valid: lc_valid
    )
  end

  describe '.canonical_key' do
    it 'ignores case, mirroring the MySQL collation ArchivesSpace relies on' do
      a = described_class.canonical_key([{ term: "Tohono O'Odham Indians", term_type: 'topical' }])
      b = described_class.canonical_key([{ term: "Tohono O'odham Indians", term_type: 'topical' }])
      expect(a).to eq(b)
    end

    it 'ignores surrounding whitespace' do
      a = described_class.canonical_key([{ term: '  Demography ', term_type: 'topical' }])
      b = described_class.canonical_key([{ term: 'Demography', term_type: 'topical' }])
      expect(a).to eq(b)
    end

    it 'treats term_type as part of the identity' do
      # /subjects/10484 (topical) and /subjects/205 (genre_form) coexist legitimately.
      a = described_class.canonical_key([{ term: 'Cyanotypes', term_type: 'topical' }])
      b = described_class.canonical_key([{ term: 'Cyanotypes', term_type: 'genre_form' }])
      expect(a).not_to eq(b)
    end

    it 'is order-sensitive, since a different order is a different heading' do
      a = described_class.canonical_key([{ term: 'Utah', term_type: 'geographic' },
                                         { term: 'History', term_type: 'topical' }])
      b = described_class.canonical_key([{ term: 'History', term_type: 'topical' },
                                         { term: 'Utah', term_type: 'geographic' }])
      expect(a).not_to eq(b)
    end
  end

  describe '.case_only_change?' do
    it 'is true when only capitalisation differs' do
      current = [{ term: "Tohono O'Odham Indians", term_type: 'topical' }]
      proposed = [{ term: "Tohono O'odham Indians", term_type: 'topical' }]
      expect(described_class.case_only_change?(current, proposed)).to be(true)
    end

    it 'is false when a trailing period is stripped, which does apply' do
      current = [{ term: 'Demography.', term_type: 'topical' }]
      proposed = [{ term: 'Demography', term_type: 'topical' }]
      expect(described_class.case_only_change?(current, proposed)).to be(false)
    end

    it 'is false when nothing changes at all' do
      terms = [{ term: 'Demography', term_type: 'topical' }]
      expect(described_class.case_only_change?(terms, terms)).to be(false)
    end

    it 'is false when the term_type changes' do
      current = [{ term: 'Colorado', term_type: 'topical' }]
      proposed = [{ term: 'Colorado', term_type: 'geographic' }]
      expect(described_class.case_only_change?(current, proposed)).to be(false)
    end
  end

  describe '.plans' do
    it 'groups records that collide only after normalization' do
      records = [
        record('/subjects/1013', [['Demography', 'topical']], changed: true),
        record('/subjects/3605', [['Demography', 'topical']], changed: false)
      ]
      plans = described_class.plans(records)
      expect(plans.length).to eq(1)
      expect(plans.first.size).to eq(2)
    end

    it 'leaves genuinely distinct records alone' do
      records = [
        record('/subjects/10484', [['Cyanotypes', 'topical']]),
        record('/subjects/205', [['Cyanotypes', 'genre_form']])
      ]
      expect(described_class.plans(records)).to be_empty
    end

    it 'handles a group of more than two' do
      # The four "Poets, American--20th century--Manuscripts" records on staging.
      terms = [['Poets, American', 'topical'], ['20th century', 'temporal'], ['Manuscripts', 'topical']]
      records = %w[/subjects/12435 /subjects/12746 /subjects/16411 /subjects/17772]
                .map { |uri| record(uri, terms, changed: true) }
      plan = described_class.plans(records).first
      expect(plan.size).to eq(4)
      expect(plan.candidates.length).to eq(3)
    end
  end

  describe 'choosing which record survives' do
    let(:terms) { [['Demography', 'topical']] }

    it 'prefers the record that needs no update' do
      records = [
        record('/subjects/1013', terms, changed: true),
        record('/subjects/3605', terms, changed: false)
      ]
      expect(described_class.plans(records).first.destination.uri).to eq('/subjects/3605')
    end

    it 'then prefers the most used' do
      records = [
        record('/subjects/100', terms, usage: 1, changed: true),
        record('/subjects/200', terms, usage: 9, changed: true)
      ]
      expect(described_class.plans(records).first.destination.uri).to eq('/subjects/200')
    end

    it 'then prefers one that already carries an authority_id' do
      records = [
        record('/subjects/100', terms, usage: 2, changed: true),
        record('/subjects/200', terms, usage: 2, changed: true, authority_id: 'http://id.loc.gov/x')
      ]
      expect(described_class.plans(records).first.destination.uri).to eq('/subjects/200')
    end

    it 'falls back to the oldest record' do
      records = [
        record('/subjects/900', terms, changed: true),
        record('/subjects/100', terms, changed: true)
      ]
      expect(described_class.plans(records).first.destination.uri).to eq('/subjects/100')
    end

    context 'when the group mixes sources' do
      let(:diaries) { [['Diaries', 'genre_form']] }

      it 'prefers LC over AAT, ahead of every other criterion' do
        # /subjects/1136 (lcsh) was merged INTO /subjects/2974 (aat) on the first run.
        records = [
          record('/subjects/2974', diaries, source: 'aat', usage: 40, changed: false, lc_valid: true),
          record('/subjects/1136', diaries, source: 'lcsh', usage: 2, changed: true, lc_valid: true)
        ]
        expect(described_class.plans(records).first.destination.uri).to eq('/subjects/1136')
      end

      it 'treats lcsh and lcnaf as equals and falls through to the usual criteria' do
        records = [
          record('/subjects/2115', [['Japan', 'geographic']], source: 'lcsh', usage: 1, lc_valid: true),
          record('/subjects/3525', [['Japan', 'geographic']], source: 'lcnaf', usage: 5, lc_valid: true)
        ]
        expect(described_class.plans(records).first.destination.uri).to eq('/subjects/3525')
      end

      it 'prefers AAT over the local genre lists' do
        records = [
          record('/subjects/5', [['Reports', 'genre_form']], source: 'aat', usage: 1),
          record('/subjects/30', [['Reports', 'genre_form']], source: 'ftamc', usage: 9),
          record('/subjects/31', [['Reports', 'genre_form']], source: 'gmgpc', usage: 9)
        ]
        plan = described_class.plans(records).first
        expect(plan.destination.uri).to eq('/subjects/5')
        expect(plan.candidates.map(&:uri)).to contain_exactly('/subjects/30', '/subjects/31')
      end

      it 'ranks unlisted sources after the listed ones' do
        records = [
          record('/subjects/1', [['Deeds', 'genre_form']], source: 'tgm', usage: 50),
          record('/subjects/2', [['Deeds', 'genre_form']], source: 'gmgpc', usage: 1)
        ]
        expect(described_class.plans(records).first.destination.uri).to eq('/subjects/2')
      end

      it 'ranks local last of all, below unlisted sources' do
        records = [
          record('/subjects/1', [['Deeds', 'genre_form']], source: 'local', usage: 50),
          record('/subjects/2', [['Deeds', 'genre_form']], source: 'tgm', usage: 1)
        ]
        expect(described_class.plans(records).first.destination.uri).to eq('/subjects/2')
      end

      it 'holds the group when the LC survivor is not established by LC' do
        # "Memorabilia": lcsh and aat records, both tier 3 variant_form.
        memorabilia = [['Memorabilia', 'genre_form']]
        records = [
          record('/subjects/100', memorabilia, source: 'lcsh', lc_valid: false),
          record('/subjects/200', memorabilia, source: 'aat', lc_valid: false)
        ]
        plans, holds = described_class.resolve(records)
        expect(plans).to be_empty
        expect(holds.first.records.map(&:uri)).to contain_exactly('/subjects/100', '/subjects/200')
      end

      it 'still merges the same-source records inside a held group' do
        memorabilia = [['Memorabilia', 'genre_form']]
        records = [
          record('/subjects/100', memorabilia, source: 'lcsh'),
          record('/subjects/200', memorabilia, source: 'aat', usage: 3),
          record('/subjects/300', memorabilia, source: 'aat', usage: 1)
        ]
        plans, holds = described_class.resolve(records)
        expect(plans.map { |p| [p.destination.uri, p.candidates.map(&:uri)] })
          .to eq([['/subjects/200', ['/subjects/300']]])
        expect(holds.length).to eq(1)
      end

      it 'prefers an established LC record over an unestablished one' do
        records = [
          record('/subjects/100', [['Diaries', 'genre_form']], source: 'lcsh', lc_valid: false, usage: 9),
          record('/subjects/200', [['Diaries', 'genre_form']], source: 'lcsh', lc_valid: true, usage: 1),
          record('/subjects/300', [['Diaries', 'genre_form']], source: 'aat')
        ]
        plans, holds = described_class.resolve(records)
        expect(holds).to be_empty
        expect(plans.first.destination.uri).to eq('/subjects/200')
      end

      it 'does not gate a merge whose survivor is not an LC record' do
        records = [
          record('/subjects/5', [['Reports', 'genre_form']], source: 'aat', lc_valid: false),
          record('/subjects/30', [['Reports', 'genre_form']], source: 'ftamc', lc_valid: false)
        ]
        plans, holds = described_class.resolve(records)
        expect(holds).to be_empty
        expect(plans.first.destination.uri).to eq('/subjects/5')
      end
    end

    it 'reports how much usage the merge would move' do
      records = [
        record('/subjects/100', terms, usage: 3, changed: false),
        record('/subjects/200', terms, usage: 2, changed: true),
        record('/subjects/300', terms, usage: 4, changed: true)
      ]
      plan = described_class.plans(records).first
      expect(plan.destination.uri).to eq('/subjects/100')
      expect(plan.usage_moved).to eq(6)
    end
  end
end
