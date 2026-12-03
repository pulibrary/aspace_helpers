require_relative '../frontend/lib/access_grid'

RSpec.describe AccessGrid do
  describe '.group_codes' do
    it 'puts default groups first in privilege order, then custom codes alphabetically' do
      groups = {
        '2' => [{ 'group_code' => 'repository-viewers' }, { 'group_code' => 'zz-custom' }],
        '3' => [{ 'group_code' => 'repository-managers' }, { 'group_code' => 'aa-custom' },
                { 'group_code' => 'repository-viewers' }]
      }

      expect(described_class.group_codes(groups))
        .to eq(%w[repository-managers repository-viewers aa-custom zz-custom])
    end

    it 'handles repositories with no groups' do
      expect(described_class.group_codes({ '2' => [] })).to eq([])
    end
  end

  describe '.reference' do
    def grp(code, perms)
      { 'group_code' => code, 'grants_permissions' => perms }
    end

    let(:repo_codes) { { '2' => 'mss', '3' => 'univarch', '4' => 'test' } }

    it 'reports no differences when every repository matches' do
      groups = %w[2 3].to_h { |rid| [rid, [grp('repository-viewers', %w[b a])]] }
      ref = described_class.reference(groups, repo_codes)
      expect(ref).to eq(codes: ['repository-viewers'], permissions: { 'repository-viewers' => %w[a b] },
                        partial: {}, differences: [])
    end

    it 'uses the list most repositories have and reports the others' do
      groups = { '2' => [grp('repository-viewers', %w[a])],
                 '3' => [grp('repository-viewers', %w[a])],
                 '4' => [grp('repository-viewers', %w[a x])] }
      ref = described_class.reference(groups, repo_codes)
      expect(ref[:permissions]).to eq('repository-viewers' => %w[a])
      expect(ref[:differences]).to eq([{ repo: 'test', group: 'repository-viewers', extra: %w[x], missing: [] }])
    end

    it 'prefers the shorter list on a tie, so extra grants never set the reference' do
      groups = { '2' => [grp('repository-viewers', %w[a x])], '3' => [grp('repository-viewers', %w[a])] }
      expect(described_class.reference(groups, repo_codes)[:permissions]).to eq('repository-viewers' => %w[a])
    end

    it 'lists groups that only some repositories have' do
      groups = { '2' => [grp('repository-viewers', %w[a]), grp('repository-project-managers', %w[a])],
                 '3' => [grp('repository-viewers', %w[a])] }
      ref = described_class.reference(groups, repo_codes)
      expect(ref[:partial]).to eq('repository-project-managers' => ['mss'])
      expect(ref[:differences]).to eq([])
    end
  end

  describe '.added_permissions' do
    let(:nested) do
      { 'repository-managers' => %w[a b c], 'repository-archivists' => %w[a b],
        'repository-viewers' => %w[a], 'export-readers' => %w[a z] }
    end

    it 'lists what each default group adds to the one below; custom groups list everything' do
      expect(described_class.added_permissions(nested.keys, nested)).to eq(
        'repository-managers' => { base: 'repository-archivists', added: %w[c] },
        'repository-archivists' => { base: 'repository-viewers', added: %w[b] },
        'repository-viewers' => { base: nil, added: %w[a] },
        'export-readers' => { base: nil, added: %w[a z] }
      )
    end

    it 'lists all permissions of a group that does not contain the group below it' do
      permissions = { 'repository-managers' => %w[a c], 'repository-archivists' => %w[a b] }
      expect(described_class.added_permissions(permissions.keys, permissions)['repository-managers'])
        .to eq(base: nil, added: %w[a c])
    end
  end

  describe '.permission_rows' do
    it 'orders permissions by how many groups grant them, then by code, keeping ungranted ones' do
      permissions = { 'm' => %w[a b c], 'v' => %w[a] }
      expect(described_class.permission_rows(%w[z c b a], permissions)).to eq(%w[a b c z])
    end
  end

  describe '.listed_users' do
    it 'lists active staff users by username, leaving out admins, system users and inactive accounts' do
      users = [
        { 'username' => 'zoe', 'is_active_user' => true },
        { 'username' => 'Ann', 'is_active_user' => true },
        { 'username' => 'gone', 'is_active_user' => false },
        { 'username' => 'admin', 'is_active_user' => true, 'is_admin' => true },
        { 'username' => 'search_indexer', 'is_active_user' => true, 'is_system_user' => true }
      ]
      expect(described_class.listed_users(users).map { |u| u['username'] }).to eq(%w[Ann zoe])
    end
  end

  describe '.changed_repos' do
    let(:original) do
      {
        '2' => ['/repositories/2/groups/10'],
        '3' => ['/repositories/3/groups/20', '/repositories/3/groups/21'],
        '4' => []
      }
    end

    it 'returns nothing when every selection matches what is stored' do
      submitted = { '2' => '/repositories/2/groups/10', '4' => 'none' }

      expect(described_class.changed_repos(original, submitted)).to eq({})
    end

    it 'returns only the repositories that changed' do
      submitted = {
        '2' => '/repositories/2/groups/11',
        '4' => '/repositories/4/groups/30'
      }

      expect(described_class.changed_repos(original, submitted)).to eq(
        '2' => ['/repositories/2/groups/11'],
        '4' => ['/repositories/4/groups/30']
      )
    end

    it 'removes every group when "none" is chosen' do
      submitted = { '2' => 'none', '3' => 'none' }

      expect(described_class.changed_repos(original, submitted)).to eq('2' => [], '3' => [])
    end

    it 'keeps several memberships when the row was left untouched' do
      expect(described_class.changed_repos(original, { '2' => '/repositories/2/groups/10' })).to eq({})
    end

    it 'replaces several memberships with the one chosen' do
      submitted = { '3' => '/repositories/3/groups/21' }

      expect(described_class.changed_repos(original, submitted)).to eq('3' => ['/repositories/3/groups/21'])
    end

    it 'ignores group URIs that belong to a different repository, or garbage' do
      submitted = { '2' => '/repositories/3/groups/20', '4' => 'garbage' }

      expect(described_class.changed_repos(original, submitted)).to eq({})
    end

    it 'ignores repositories that were not on the rendered grid' do
      submitted = { '99' => '/repositories/99/groups/1' }

      expect(described_class.changed_repos(original, submitted)).to eq({})
    end
  end
end
