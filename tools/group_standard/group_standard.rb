# frozen_string_literal: true

require 'json'

# Aligns group permissions with group_standard.json across repositories.
module GroupStandard
  STANDARD_PATH = File.join(__dir__, 'group_standard.json')

  Standard = Struct.new(:groups, :remove_groups, :move_active_members, keyword_init: true) do
    # Group codes from most to least privileged, as listed in the JSON.
    def ranked_codes
      groups.keys
    end

    # True if `code` is `target` or ranks above it.
    def at_least?(code, target)
      ranked_codes.index(code) <= ranked_codes.index(target)
    end
  end

  def self.load_standard(path = STANDARD_PATH)
    data = JSON.parse(File.read(path))
    Standard.new(groups: data.fetch('groups').transform_values(&:sort),
                 remove_groups: data.fetch('remove_groups', []),
                 move_active_members: data.fetch('move_active_members', {}))
  end

  # Returns actions in the order they must run
  def self.plan(standard:, repos:, groups_by_repo:, active:)
    each_repo(repos, groups_by_repo) { |repo, groups| RepoPlanner.new(standard, repo, groups, active).actions }
  end

  # Users in more than one standard group in a repository.
  def self.redundant_memberships(standard:, repos:, groups_by_repo:, active:)
    each_repo(repos, groups_by_repo) do |repo, groups|
      RepoPlanner.new(standard, repo, groups, active).redundant_memberships
    end
  end

  def self.redundant_removals(standard:, repos:, groups_by_repo:, active:)
    each_repo(repos, groups_by_repo) do |repo, groups|
      RepoPlanner.new(standard, repo, groups, active).redundant_removal_actions
    end
  end

  def self.each_repo(repos, groups_by_repo, &)
    repos.sort_by { |r| r['repo_code'].to_s }.flat_map do |repo|
      yield(repo, groups_by_repo.fetch(repo['uri'], []))
    end
  end

  def self.describe(action)
    Describer.describe(action)
  end

  def self.apply(client, actions, out: $stdout)
    Applier.new(client, out).run(actions)
  end

  # Works out the changes for one repository.
  class RepoPlanner
    def initialize(standard, repo, groups, active)
      @standard = standard
      @repo = repo
      @by_code = groups.to_h { |g| [g['group_code'], g] }
      @active = active
    end

    def actions
      deletes = removed_group_actions
      standard_group_actions + custom_group_actions + deletes
    end

    def redundant_memberships
      held = Hash.new { |h, k| h[k] = [] }
      @standard.ranked_codes.each do |code|
        members(code).select { |u| active?(u) }.each { |u| held[u] << code }
      end
      held.select { |_, codes| codes.size > 1 }.sort.map do |user, codes|
        { repo: @repo['repo_code'], user: user, groups: codes }
      end
    end

    def redundant_removal_actions
      lower = Hash.new { |h, k| h[k] = [] }
      redundant_memberships.each { |r| r[:groups].drop(1).each { |code| lower[code] << r[:user] } }
      @standard.ranked_codes.filter_map do |code|
        next if lower[code].empty?

        base(code, :update_group).merge(permissions: nil, add_perms: [], remove_perms: [], add_members: [],
                                        remove_members: [], remove_redundant: lower[code].sort)
      end
    end

    private

    def active?(user)
      @active.fetch(user, true)
    end

    def members(code)
      @by_code.dig(code, 'member_usernames') || []
    end

    def base(code, type)
      { type: type, repo: @repo['repo_code'], repo_uri: @repo['uri'], group_code: code,
        group_uri: @by_code.dig(code, 'uri') }
    end

    # must run before standard_group_actions.
    def removed_group_actions
      @incoming = Hash.new { |h, k| h[k] = [] }
      @standard.remove_groups.select { |code| @by_code.key?(code) }.map { |code| removal_action(code) }
    end

    def removal_action(code)
      target = @standard.move_active_members[code]
      active, inactive = members(code).partition { |u| active?(u) }
      moved, covered = target ? active.partition { |u| needs_move?(u, target) } : [[], []]
      @incoming[target].concat(moved) if target
      base(code, :delete_group).merge(moved_to: target, moved: moved, already_covered: covered,
                                      dropped_inactive: inactive)
    end

    # A user moves unless they already hold the target group or a higher one.
    def needs_move?(user, target)
      @standard.ranked_codes.none? { |c| members(c).include?(user) && @standard.at_least?(c, target) }
    end

    def standard_group_actions
      @standard.groups.filter_map do |code, permissions|
        next create_action(code, permissions) unless @by_code.key?(code)

        update_action(code, permissions, @incoming[code] - members(code))
      end
    end

    # Inactive users
    def custom_group_actions
      codes = @by_code.keys - @standard.groups.keys - @standard.remove_groups
      codes.sort.filter_map { |code| update_action(code, nil, []) }
    end

    def create_action(code, permissions)
      base(code, :create_group).merge(permissions: permissions, add_members: @incoming[code].sort)
    end

    def update_action(code, permissions, add_members)
      current = (@by_code[code]['grants_permissions'] || []).sort
      changes = { add_perms: permissions ? permissions - current : [],
                  remove_perms: permissions ? current - permissions : [],
                  add_members: add_members.sort,
                  remove_members: members(code).reject { |u| active?(u) }.sort }
      return if changes.values.all?(&:empty?)

      base(code, :update_group).merge(permissions: permissions).merge(changes)
    end
  end

  # One line of report text per action.
  module Describer
    module_function

    def describe(action)
      where = "#{action[:repo]} #{action[:group_code]}"
      case action[:type]
      when :create_group then "CREATE #{where} with #{action[:permissions].size} permissions#{create_details(action)}"
      when :update_group then "UPDATE #{where}: #{update_details(action)}"
      when :delete_group then "DELETE #{where}#{delete_details(action)}"
      end
    end

    def create_details(action)
      action[:add_members].any? ? "; members: #{action[:add_members].join(', ')}" : ''
    end

    def update_details(action)
      { add_perms: 'add permissions', remove_perms: 'remove permissions',
        add_members: 'add members', remove_members: 'remove inactive members',
        remove_redundant: 'remove members already in a higher group' }
        .filter_map { |key, label| "#{label}: #{action[key].join(', ')}" if Array(action[key]).any? }
        .join('; ')
    end

    def delete_details(action)
      target = action[:moved_to]
      [("moving #{action[:moved].join(', ')} to #{target}" if action[:moved].any?),
       ("#{action[:already_covered].join(', ')} already in #{target} or higher" if action[:already_covered].any?),
       ("dropping inactive #{action[:dropped_inactive].join(', ')}" if action[:dropped_inactive].any?)]
        .compact.map { |part| "; #{part}" }.join
    end
  end

  # Runs the actions; skips a repository's deletes after a failure there.
  class Applier
    def initialize(client, out)
      @client = client
      @out = out
      @failed_repos = []
    end

    def run(actions)
      actions.map do |action|
        result = skip?(action) ? skipped : send("apply_#{action[:type]}", action)
        @failed_repos << action[:repo_uri] unless result[:ok]
        report(action, result)
        result.merge(action: action)
      end
    end

    private

    def skip?(action)
      action[:type] == :delete_group && @failed_repos.include?(action[:repo_uri])
    end

    def skipped
      { ok: false, message: 'skipped: an earlier change in this repository failed' }
    end

    def report(action, result)
      note = result[:message] ? " (#{result[:message]})" : ''
      @out.puts "#{result[:ok] ? 'OK  ' : 'FAIL'} #{Describer.describe(action)}#{note}"
    end

    def apply_create_group(action)
      label = action[:group_code].delete_prefix('repository-').tr('-', ' ').capitalize
      body = { 'jsonmodel_type' => 'group', 'group_code' => action[:group_code], 'description' => label,
               'grants_permissions' => action[:permissions], 'member_usernames' => action[:add_members] }
      status(@client.post("#{action[:repo_uri]}/groups", body))
    end

    def apply_update_group(action)
      fresh = fetch(action[:group_uri])
      return fresh unless fresh[:ok]

      group = fresh[:group]
      group['grants_permissions'] = action[:permissions] if action[:permissions]
      change_members = (action[:add_members] + leaving(action)).any?
      group['member_usernames'] = updated_members(group, action) if change_members
      status(@client.post(action[:group_uri], group, with_members: change_members))
    end

    def updated_members(group, action)
      ((group['member_usernames'] || []) - leaving(action) + action[:add_members]).uniq
    end

    def leaving(action)
      action[:remove_members] + Array(action[:remove_redundant])
    end

    # Re-checks right before deleting
    def apply_delete_group(action)
      fresh = fetch(action[:group_uri])
      return fresh unless fresh[:ok]

      planned = action[:moved] + action[:already_covered] + action[:dropped_inactive]
      unplanned = (fresh[:group]['member_usernames'] || []) - planned
      return { ok: false, message: "not deleted: unplanned members #{unplanned.join(', ')}" } if unplanned.any?

      status(@client.delete(action[:group_uri]))
    end

    def fetch(uri)
      response = @client.get(uri, query: { with_members: true })
      response.status_code == 200 ? { ok: true, group: response.parsed } : status(response)
    end

    def status(response)
      return { ok: true } if response.status_code == 200

      error = response.parsed.is_a?(Hash) ? response.parsed['error'] : response.body
      { ok: false, message: "HTTP #{response.status_code}: #{error}" }
    end
  end
end
