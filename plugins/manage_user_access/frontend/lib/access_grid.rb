# Pure helpers for the access grid. No ArchivesSpace dependencies, so they
# can be specced without booting the application.
module AccessGrid
  # Default groups ArchivesSpace creates in every new repository, most to
  # least privileged. Custom group codes sort alphabetically after these.
  DEFAULT_GROUP_ORDER = %w[
    repository-managers
    repository-project-managers
    repository-archivists
    repository-advanced-data-entry
    repository-basic-data-entry
    repository-viewers
  ].freeze

  # groups_by_repo: { repo_id => [group JSON hashes] }
  # Returns the column order for the grid.
  def self.group_codes(groups_by_repo)
    codes = groups_by_repo.values.flatten.map { |g| g['group_code'] }.uniq
    known = DEFAULT_GROUP_ORDER & codes
    known + (codes - known).sort
  end

  # groups_by_repo: { repo_id => [group JSON hashes] }
  # repo_codes:     { repo_id => repo code }
  #
  # The groups should be identical in every repository, so the reference
  # table shows one permission list per group code: the list most
  # repositories have. Returns
  #   codes:       column order
  #   permissions: { group_code => sorted permission codes }
  #   partial:     { group_code => [repo codes that have it] }, for groups
  #                missing from some repositories
  #   differences: [{ repo:, group:, extra: [...], missing: [...] }]
  def self.reference(groups_by_repo, repo_codes)
    codes = group_codes(groups_by_repo)
    by_repo = groups_by_repo.transform_values do |groups|
      groups.to_h { |g| [g['group_code'], (g['grants_permissions'] || []).sort] }
    end
    permissions = codes.to_h { |code| [code, most_common(by_repo.values.filter_map { |perms| perms[code] })] }

    { codes: codes, permissions: permissions,
      partial: partial_groups(codes, by_repo, repo_codes),
      differences: differences(codes, by_repo, repo_codes, permissions) }
  end

  # Ties go to the shorter list, so a repository with extra grants never
  # defines the reference.
  def self.most_common(lists)
    lists.tally.max_by { |list, count| [count, -list.size] }&.first || []
  end

  def self.partial_groups(codes, by_repo, repo_codes)
    codes.each_with_object({}) do |code, partial|
      holders = by_repo.select { |_, perms| perms.key?(code) }.keys
      next if holders.size == by_repo.size

      partial[code] = holders.map { |rid| repo_codes[rid].to_s }.sort
    end
  end

  def self.differences(codes, by_repo, repo_codes, permissions)
    found = by_repo.flat_map do |rid, perms|
      codes.filter_map do |code|
        next unless perms.key?(code) && perms[code] != permissions[code]

        { repo: repo_codes[rid].to_s, group: code,
          extra: perms[code] - permissions[code], missing: permissions[code] - perms[code] }
      end
    end
    found.sort_by { |d| [d[:repo], codes.index(d[:group])] }
  end

  # What each group adds to the default group below it, for the grid's
  # header tooltips. The defaults are nested, so these lists stay short.
  # Returns { group_code => { base: lower group code or nil, added: [...] } };
  # custom groups, the lowest default group, and any group that lacks some
  # of the lower group's permissions (not nested, e.g. before the group
  # standard is applied) have base nil and list all their permissions.
  def self.added_permissions(codes, permissions)
    defaults = DEFAULT_GROUP_ORDER & codes
    codes.to_h do |code|
      base = defaults.include?(code) ? defaults[defaults.index(code) + 1] : nil
      base = nil if base && (permissions[base] - permissions[code]).any?
      added = base ? permissions[code] - permissions[base] : permissions[code]
      [code, { base: base, added: added }]
    end
  end

  # Permission rows for the reference table: granted by the most groups
  # first, so the nesting reads as a staircase; then by code.
  def self.permission_rows(all_codes, permissions)
    held_by = ->(perm) { permissions.count { |_, perms| perms.include?(perm) } }
    (all_codes | permissions.values.flatten).uniq.sort_by { |perm| [-held_by.call(perm), perm] }
  end

  # Users the grid lists: active accounts other than administrators and system
  # users (who have access everywhere), sorted by username. Inactive accounts
  # are reactivated on core's Manage Users page first.
  def self.listed_users(users)
    users.reject { |u| u['is_admin'] || u['is_system_user'] || u['is_active_user'] == false }
         .sort_by { |u| u['username'].to_s.downcase }
  end

  # Value of the "none" radio button: remove the user from every group in
  # that repository.
  NONE = 'none'.freeze

  # original:  { repo_id => [group URIs the user holds] }
  # submitted: { repo_id => one group URI, or NONE }
  #
  # The grid offers one group per repository. Returns { repo_id => [group URIs] }
  # for repositories whose selection differs from what is stored.
  #
  # A repository missing from the submission was left untouched: that only
  # happens when the user holds several groups there, so no radio button
  # starts selected. Leaving it out keeps those memberships as they are.
  # Only repos present in `original` are considered, and a URI from another
  # repository is ignored (the backend would pass nils to User#add_to_groups).
  def self.changed_repos(original, submitted)
    original.each_with_object({}) do |(repo_id, uris), changed|
      choice = submitted[repo_id].to_s
      wanted =
        if choice == NONE
          []
        elsif choice.start_with?("/repositories/#{repo_id}/groups/")
          [choice]
        else
          next
        end
      changed[repo_id] = wanted unless wanted == Array(uris).sort
    end
  end
end
