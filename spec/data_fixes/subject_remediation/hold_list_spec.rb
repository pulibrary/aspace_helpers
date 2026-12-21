# frozen_string_literal: true

require 'tmpdir'
require_relative '../../../data_fixes/subject_remediation/lcsh_reconciliation/hold_list'

RSpec.describe HoldList do
  it 'reads the held URIs' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'hold_list.csv')
      File.write(path, "uri,reason,added\n/subjects/1337,pending decision,2026-10-09\n /subjects/642 ,merge on hold,2026-10-09\n")
      expect(described_class.uris(path)).to eq(Set['/subjects/1337', '/subjects/642'])
    end
  end

  it 'ignores blank rows' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'hold_list.csv')
      File.write(path, "uri,reason,added\n,,\n/subjects/1337,x,2026-10-09\n")
      expect(described_class.uris(path)).to eq(Set['/subjects/1337'])
    end
  end

  it 'is empty when there is no list' do
    expect(described_class.uris('/nonexistent/hold_list.csv')).to be_empty
  end
end
