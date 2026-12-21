# frozen_string_literal: true

require 'tmpdir'
require_relative '../../../data_fixes/subject_remediation/lcsh_reconciliation/subject_normalizer'

# All fixtures below are real heading strings taken from the November 2023 export
# (reports/subject_remediation/subjects_test.csv).
RSpec.describe SubjectNormalizer do
  describe '.normalize_heading' do
    it 'collapses the spaced delimiter that breaks id.loc.gov lookup' do
      expect(described_class.normalize_heading('Illustrators -- United States.'))
        .to eq('Illustrators--United States.')
    end

    it 'normalizes an em dash used as a delimiter' do
      expect(described_class.normalize_heading('Photographs — Greece — 20th century'))
        .to eq('Photographs--Greece--20th century')
    end

    it 'handles a missing space on one side of the delimiter' do
      expect(described_class.normalize_heading('Ecosystem management --Venezuela.'))
        .to eq('Ecosystem management--Venezuela.')
    end

    it 'collapses runs of internal whitespace' do
      expect(described_class.normalize_heading('Photographs    -- Greece   -- Chios Island --  20th century.'))
        .to eq('Photographs--Greece--Chios Island--20th century.')
    end

    it 'strips leading whitespace left by the EAD import' do
      expect(described_class.normalize_heading(' Prison reform.')).to eq('Prison reform.')
    end
  end

  describe '.segments' do
    # Found on production 2026-10-09: 40 headings delimited with " - " and two with a
    # horizontal bar were read as one unmatchable segment.
    it 'splits on a spaced single hyphen' do
      expect(described_class.segments('Legislators - New Jersey - 20th century.'))
        .to eq(['Legislators', 'New Jersey', '20th century.'])
    end

    it 'splits on a horizontal bar' do
      expect(described_class.segments('Novelists, American–20th century―Manuscripts.'))
        .to eq(['Novelists, American', '20th century', 'Manuscripts.'])
    end

    it 'does not split a spaced date range (and closes it up)' do
      expect(described_class.segments('United States -- History -- Civil War, 1861 - 1865'))
        .to eq(['United States', 'History', 'Civil War, 1861-1865'])
    end

    it 'does not split an unspaced hyphen' do
      expect(described_class.segments('African-American studies -- Saint-Paul (Alpes Maritimes)'))
        .to eq(['African-American studies', 'Saint-Paul (Alpes Maritimes)'])
    end

    it 'splits on the normalized delimiter' do
      expect(described_class.segments('Libraries -- United States -- History -- 19th century -- Sources'))
        .to eq(['Libraries', 'United States', 'History', '19th century', 'Sources'])
    end

    it 'keeps a comma-bearing subdivision intact' do
      expect(described_class.segments('Women -- Legal status, laws, etc. -- United States'))
        .to eq(['Women', 'Legal status, laws, etc.', 'United States'])
    end

    it 'does not split on a hyphenated date range' do
      expect(described_class.segments('Greece -- History -- Occupation, 1941-1944 -- Atrocities'))
        .to eq(['Greece', 'History', 'Occupation, 1941-1944', 'Atrocities'])
    end

    it 'drops empty segments from a trailing delimiter' do
      expect(described_class.segments('Diaries --')).to eq(['Diaries'])
    end
  end

  describe '.abbreviation?' do
    it 'recognizes a trailing abbreviation that owns its period' do
      expect(described_class.abbreviation?('Legal status, laws, etc.')).to be(true)
    end

    it 'recognizes a multi-dot abbreviation' do
      expect(described_class.abbreviation?('Washington, D.C.')).to be(true)
    end

    it 'recognizes a trailing initial' do
      expect(described_class.abbreviation?('Smith, John A.')).to be(true)
    end

    it 'treats an ordinary trailing period as an import artifact' do
      expect(described_class.abbreviation?('United States.')).to be(false)
    end

    it 'is false when there is no trailing period at all' do
      expect(described_class.abbreviation?('United States')).to be(false)
    end
  end

  describe '.candidates' do
    it 'prefers the stripped form for an ordinary trailing period' do
      expect(described_class.candidates('United States.')).to eq(['United States', 'United States.'])
    end

    it 'prefers the intact form for an abbreviation' do
      expect(described_class.candidates('Legal status, laws, etc.'))
        .to eq(['Legal status, laws, etc.', 'Legal status, laws, etc'])
    end

    it 'offers a single form when there is no trailing period' do
      expect(described_class.candidates('Football players')).to eq(['Football players'])
    end
  end

  describe '.match_key' do
    it 'collapses case and the trailing period so variants share a bucket' do
      expect(described_class.match_key('United States.')).to eq(described_class.match_key('united states'))
    end

    it 'distinguishes genuinely different terms' do
      expect(described_class.match_key('Diaries')).not_to eq(described_class.match_key('Diaries, American'))
    end
  end

  describe 'formatting repairs (production 2026-10-09)' do
    seg = ->(s) { described_class.segments(s) }

    it 'turns a curly apostrophe into the one LC uses' do
      expect(seg.call("Children’s rights -- Brazil")).to eq(["Children's rights", 'Brazil'])
    end

    it 'keeps the modifier-letter apostrophe ALA-LC romanization uses' do
      expect(seg.call("Qur\u02BCan -- Criticism, interpretation, etc.")).to eq(["Qur\u02BCan", 'Criticism, interpretation, etc.'])
    end

    it 'closes up spaces inside a date range' do
      expect(seg.call('World War, 1939 -1945')).to eq(['World War, 1939-1945'])
      expect(seg.call('World War, 1914 - 1918 -- Personal narratives')).to eq(['World War, 1914-1918', 'Personal narratives'])
    end

    it 'repairs a malformed century' do
      expect(seg.call('English poetry -- 19 century.')).to eq(['English poetry', '19th century.'])
      expect(seg.call('Poets -- 20thcentury')).to eq(['Poets', '20th century'])
      expect(seg.call('Diaries -- 20th. century')).to eq(['Diaries', '20th century'])
      expect(seg.call('Letters -- 21 century')).to eq(['Letters', '21st century'])
      expect(seg.call('Letters -- 12 century')).to eq(['Letters', '12th century'])
    end

    it 'leaves a century range alone' do
      expect(seg.call('Painting -- 17th-18th centuries')).to eq(['Painting', '17th-18th centuries'])
    end

    it 'drops a stray leading hyphen, but not from a date' do
      expect(seg.call('Ethiopia -- -Philosophy')).to eq(%w[Ethiopia Philosophy])
      expect(seg.call('Imprints -- -1800')).to eq(['Imprints', '-1800'])
    end

    it 'drops a stray trailing comma or semicolon' do
      expect(seg.call('Spain -- Civil War, 1936-1939,')).to eq(['Spain', 'Civil War, 1936-1939'])
      expect(seg.call('Gilden v. Crooke;')).to eq(['Gilden v. Crooke'])
    end

    it 'puts a space before a parenthetical qualifier' do
      expect(seg.call('Berlin(Germany)')).to eq(['Berlin (Germany)'])
    end

    it 'keeps an open date range ending in a hyphen' do
      expect(seg.call('Carter, Jimmy, 1924-')).to eq(['Carter, Jimmy, 1924-'])
    end
  end

  describe 'segment corrections' do
    around do |example|
      described_class.corrections = { 'corespondence' => 'Correspondence', 'great britian' => 'Great Britain' }
      example.run
    ensure
      described_class.corrections = nil
    end

    it 'replaces an accepted misspelling, whatever its case' do
      expect(described_class.segments('great Britian -- Corespondence'))
        .to eq(['Great Britain', 'Correspondence'])
    end

    it 'keeps the trailing period for the period handling downstream' do
      expect(described_class.segments('Diaries -- Corespondence.')).to eq(%w[Diaries Correspondence.])
    end

    it 'leaves a segment that only contains the misspelling alone' do
      expect(described_class.segments('Corespondence schools')).to eq(['Corespondence schools'])
    end

    it 'loads from the CSV' do
      path = File.join(Dir.mktmpdir, 'c.csv')
      File.write(path, "from,to,subject_uris\nUnted States,United States,/subjects/1\n")
      expect(described_class.load_corrections(path)).to eq('unted states' => 'United States')
    end
  end

  describe '.strip_trailing_period' do
    it 'drops a space left before the period' do
      # /subjects/2238 "College sports - New Jersey - Princeton ." produced "Princeton ".
      expect(described_class.strip_trailing_period('Princeton .')).to eq('Princeton')
    end
  end

  describe '.tidy_term' do
    it 'strips a doubled trailing period' do
      # /subjects/9254 "Letters.." survived the first run beside /subjects/11682 "Letters".
      expect(described_class.tidy_term('Letters..')).to eq('Letters')
    end

    it 'canonicalizes delimiters inside a run-on term without splitting it' do
      expect(described_class.tidy_term('Letters --20th century.')).to eq('Letters--20th century')
    end

    it 'strips periods from inner segments too' do
      expect(described_class.tidy_term('Mormons -- Utah -- History. -- 19th century'))
        .to eq('Mormons--Utah--History--19th century')
    end

    it 'keeps a period that belongs to an abbreviation' do
      expect(described_class.tidy_term('Legal status, laws, etc.')).to eq('Legal status, laws, etc.')
      expect(described_class.tidy_term('Washington, D.C.')).to eq('Washington, D.C.')
    end

    it 'leaves the wording and capitalisation alone' do
      expect(described_class.tidy_term('contact sheets')).to eq('contact sheets')
      expect(described_class.tidy_term('Manuscripts (for publication).')).to eq('Manuscripts (for publication)')
    end
  end
end
