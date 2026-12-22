# frozen_string_literal: true

require_relative '../../tools/group_standard/group_standard'

module GroupStandardSpec
  Response = Struct.new(:status_code, :parsed, :body)

  # Stands in for ArchivesSpace::Client: records calls and serves groups from
  # a hash, as the backend would. No network.
  class FakeClient
    attr_reader :calls, :groups

    def initialize(groups, fail_posts: [])
      @groups = groups
      @fail_posts = fail_posts
      @calls = []
    end

    def get(path, query: {})
      @calls << [:get, path, query]
      group = @groups[path]
      group ? Response.new(200, JSON.parse(group.to_json)) : Response.new(404, { 'error' => 'missing' })
    end

    def post(path, body, params = {})
      @calls << [:post, path, body, params]
      return Response.new(500, { 'error' => 'boom' }) if @fail_posts.include?(path)

      @groups[path] = body if @groups.key?(path)
      Response.new(200, {})
    end

    def delete(path)
      @calls << [:delete, path]
      @groups.delete(path)
      Response.new(200, {})
    end

    def last_post
      @calls.reverse.find { |c| c[0] == :post }
    end
  end
end

RSpec.describe GroupStandard do
  let(:standard) do
    GroupStandard::Standard.new(
      groups: {
        'repository-managers' => %w[a b c],
        'repository-archivists' => %w[a b],
        'repository-viewers' => %w[a]
      },
      remove_groups: ['repository-project-managers'],
      move_active_members: { 'repository-project-managers' => 'repository-archivists' }
    )
  end
  let(:repo) { { 'uri' => '/repositories/2', 'repo_code' => 'mss' } }
  let(:matching) do
    [group('repository-managers', %w[c b a]), group('repository-archivists', %w[a b]),
     group('repository-viewers', %w[a])]
  end
  let(:out) { StringIO.new }

  def group(code, perms, members = [], id: code.hash.abs % 1000)
    { 'uri' => "/repositories/2/groups/#{id}", 'group_code' => code,
      'grants_permissions' => perms, 'member_usernames' => members }
  end

  def plan(groups, active = {})
    described_class.plan(standard: standard, repos: [repo],
                         groups_by_repo: { repo['uri'] => groups }, active: active)
  end

  def update_action(grp, permissions: grp['grants_permissions'], add_members: [], remove_members: [])
    { type: :update_group, repo: 'mss', repo_uri: repo['uri'], group_code: grp['group_code'],
      group_uri: grp['uri'], permissions: permissions, add_perms: [], remove_perms: [],
      add_members: add_members, remove_members: remove_members }
  end

  def delete_action(grp, moved:)
    { type: :delete_group, repo: 'mss', repo_uri: repo['uri'], group_code: grp['group_code'],
      group_uri: grp['uri'], moved_to: 'repository-archivists', moved: moved,
      already_covered: [], dropped_inactive: [] }
  end

  describe 'the PUL definition in group_standard.json' do
    it 'is nested: every group has all permissions of the group below it' do
      groups = described_class.load_standard.groups.values
      groups.each_cons(2) { |higher, lower| expect(lower - higher).to eq([]) }
    end
  end

  describe '.plan' do
    it 'does nothing when every group matches, regardless of permission order' do
      expect(plan(matching)).to eq([])
    end

    it 'adds and removes permissions to match the standard' do
      groups = matching.dup
      groups[1] = group('repository-archivists', %w[a x])
      expect(plan(groups).first).to include(type: :update_group, group_code: 'repository-archivists',
                                            add_perms: ['b'], remove_perms: ['x'],
                                            add_members: [], remove_members: [])
    end

    it 'creates a missing standard group' do
      action = plan(matching.first(2)).first
      expect(action).to include(type: :create_group, group_code: 'repository-viewers', permissions: ['a'])
    end

    it 'removes inactive users from standard and custom groups, but keeps unknown users' do
      groups = matching.dup
      groups[2] = group('repository-viewers', %w[a], %w[gone kept unknown])
      groups << group('export-readers', %w[a], %w[gone svc])
      actions = plan(groups, 'gone' => false, 'kept' => true, 'svc' => true)
      expect(actions.map { |a| [a[:group_code], a[:remove_members], a[:permissions]] })
        .to eq([['repository-viewers', ['gone'], ['a']], ['export-readers', ['gone'], nil]])
    end

    it 'moves active members of a removed group, then deletes it' do
      groups = matching + [group('repository-project-managers', %w[a], %w[pat old])]
      actions = plan(groups, 'pat' => true, 'old' => false)
      expect(actions.map { |a| [a[:type], a[:group_code]] })
        .to eq([[:update_group, 'repository-archivists'], [:delete_group, 'repository-project-managers']])
      expect(actions.first[:add_members]).to eq(['pat'])
      expect(actions.last).to include(moved: ['pat'], already_covered: [], dropped_inactive: ['old'])
    end

    it 'does not move someone who already holds the target group or a higher one' do
      groups = matching.dup
      groups[0] = group('repository-managers', %w[a b c], ['boss'])
      groups << group('repository-project-managers', %w[a], ['boss'])
      actions = plan(groups, 'boss' => true)
      expect(actions.map { |a| a[:type] }).to eq([:delete_group])
      expect(actions.first).to include(moved: [], already_covered: ['boss'])
    end
  end

  describe '.redundant_memberships' do
    it 'lists users in several standard groups, highest first' do
      groups = [group('repository-viewers', [], %w[ann]), group('repository-managers', [], %w[ann]),
                group('export-readers', [], %w[ann])]
      result = described_class.redundant_memberships(standard: standard, repos: [repo],
                                                     groups_by_repo: { repo['uri'] => groups }, active: {})
      expect(result).to eq([{ repo: 'mss', user: 'ann', groups: %w[repository-managers repository-viewers] }])
    end
  end

  describe '.redundant_removals' do
    let(:actions) do
      groups = [group('repository-managers', [], %w[ann]), group('repository-archivists', [], %w[ann bob]),
                group('repository-viewers', [], %w[ann bob cat])]
      described_class.redundant_removals(standard: standard, repos: [repo],
                                         groups_by_repo: { repo['uri'] => groups }, active: {})
    end

    it 'takes each user out of every standard group but their highest' do
      expect(actions.map { |a| [a[:type], a[:group_code], a[:remove_redundant], a[:permissions]] })
        .to eq([[:update_group, 'repository-archivists', %w[ann], nil],
                [:update_group, 'repository-viewers', %w[ann bob], nil]])
    end

    it 'describes the removal' do
      expect(described_class.describe(actions.last))
        .to eq('UPDATE mss repository-viewers: remove members already in a higher group: ann, bob')
    end
  end

  describe '.apply' do
    it 'removes redundant members without changing permissions' do
      g = group('repository-viewers', %w[a], %w[ann cat])
      client = GroupStandardSpec::FakeClient.new({ g['uri'] => g })
      action = update_action(g, permissions: nil).merge(remove_redundant: ['ann'])
      described_class.apply(client, [action], out: out)

      _, _, body, params = client.last_post
      expect([params, body['grants_permissions'], body['member_usernames']])
        .to eq([{ with_members: true }, %w[a], %w[cat]])
    end

    it 'updates permissions without touching members (with_members=false)' do
      g = group('repository-archivists', %w[a x], %w[ann bob])
      client = GroupStandardSpec::FakeClient.new({ g['uri'] => g })
      described_class.apply(client, [update_action(g, permissions: %w[a b])], out: out)

      _, _, body, params = client.last_post
      expect([params, body['grants_permissions'], body['member_usernames']])
        .to eq([{ with_members: false }, %w[a b], %w[ann bob]])
    end

    it 'changes members against a fresh copy, keeping members added since the plan' do
      g = group('repository-archivists', %w[a b], %w[ann gone newcomer])
      client = GroupStandardSpec::FakeClient.new({ g['uri'] => g })
      described_class.apply(client, [update_action(g, add_members: ['pat'], remove_members: ['gone'])], out: out)

      _, _, body, params = client.last_post
      expect(params).to eq(with_members: true)
      expect(body['member_usernames']).to contain_exactly('ann', 'newcomer', 'pat')
    end

    it 'refuses to delete a group that has gained an unplanned member' do
      g = group('repository-project-managers', %w[a], %w[pat surprise])
      client = GroupStandardSpec::FakeClient.new({ g['uri'] => g })
      result = described_class.apply(client, [delete_action(g, moved: ['pat'])], out: out).first

      expect(result).to include(ok: false, message: a_string_including('surprise'))
      expect(client.calls.map(&:first)).not_to include(:delete)
    end

    it 'skips deletes in a repository where an earlier change failed' do
      arch = group('repository-archivists', %w[a b], [], id: 1)
      pm = group('repository-project-managers', %w[a], ['pat'], id: 2)
      client = GroupStandardSpec::FakeClient.new({ arch['uri'] => arch, pm['uri'] => pm }, fail_posts: [arch['uri']])
      actions = [update_action(arch, add_members: ['pat']), delete_action(pm, moved: ['pat'])]

      results = described_class.apply(client, actions, out: out)
      expect(results.map { |r| r[:message] }).to match(['HTTP 500: boom', a_string_including('skipped')])
      expect(client.groups).to have_key(pm['uri'])
    end
  end
end
