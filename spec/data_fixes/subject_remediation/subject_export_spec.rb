# frozen_string_literal: true

require_relative '../../../data_fixes/subject_remediation/lcsh_reconciliation/subject_export'

RSpec.describe SubjectExport do
  def subject_with(terms)
    SubjectExport::Subject.new(uri: '/subjects/1', title: 't', source: 'lcsh',
                        authority_id: nil, used: [], terms: terms)
  end

  describe '#segments' do
    it 'preserves an open-ended chronological subdivision' do
      # /subjects/10043: joining terms and re-splitting turned "1889-" into "1889",
      # because "1889-" + "--" + "Sources" reads as "1889---Sources".
      record = subject_with([
                              { term: 'Washington (State)', term_type: 'geographic' },
                              { term: 'History', term_type: 'topical' },
                              { term: '1889-', term_type: 'temporal' },
                              { term: 'Sources', term_type: 'genre_form' }
                            ])
      expect(record.segments).to eq(['Washington (State)', 'History', '1889-', 'Sources'])
    end

    it 'still splits a stringy single term' do
      record = subject_with([{ term: 'Libraries -- United States -- History', term_type: 'topical' }])
      expect(record.segments).to eq(['Libraries', 'United States', 'History'])
    end

    it 'splits a stringy term inside an already-multi-term record' do
      record = subject_with([
                              { term: 'Art -- France', term_type: 'topical' },
                              { term: '20th century', term_type: 'temporal' }
                            ])
      expect(record.segments).to eq(['Art', 'France', '20th century'])
    end
  end

  describe '#stringy?' do
    it 'is true for one term carrying delimiters' do
      expect(subject_with([{ term: 'A -- B', term_type: 'topical' }])).to be_stringy
    end

    it 'is true for a PARTLY split record whose first term is still a run-on' do
      # /subjects/10008 -- two terms, but one still carries delimiters. Testing only
      # terms.length == 1 reported these as tidy.
      record = subject_with([
                              { term: 'Archaeological expeditions -- Mexico -- Chiapas.', term_type: 'topical' },
                              { term: '20th century', term_type: 'temporal' }
                            ])
      expect(record).to be_stringy
    end

    it 'is false for a properly split record' do
      record = subject_with([{ term: 'A', term_type: 'topical' }, { term: 'B', term_type: 'topical' }])
      expect(record).not_to be_stringy
    end
  end
end
