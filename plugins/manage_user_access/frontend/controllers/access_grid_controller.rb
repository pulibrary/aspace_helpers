# Manage Active Users: one grid per user for setting group membership in
# every repository at once, plus a reference table of group permissions.
class AccessGridController < ApplicationController
  set_access_control 'administer_system' => %i[index edit update permissions]

  def index
    @users = AccessGrid.listed_users(all_users)
  end

  def edit
    @user = fetch_user or return
    load_grid
  end

  # Reference table: which permissions each group grants.
  def permissions
    load_repos_and_groups
    @reference = AccessGrid.reference(@groups, repo_codes)
    @descriptions = (JSONModel::HTTP.get_json('/permissions', level: 'repository') || [])
                    .to_h { |p| [p['permission_code'], p['description']] }
    @rows = AccessGrid.permission_rows(@descriptions.keys, @reference[:permissions])
  end

  def update
    @user = fetch_user or return

    original  = params.fetch(:original, {}).to_unsafe_h.transform_values { |v| v.to_s.split }
    submitted = params.fetch(:groups, {}).to_unsafe_h
    changes   = AccessGrid.changed_repos(original, submitted)

    failed = changes.reject { |repo_id, uris| save_groups(repo_id, uris) }.keys
    report_result(changes.size, failed)

    # Always reload from the backend so the grid shows what was actually stored.
    redirect_to action: :edit, id: params[:id]
  end

  private

  def report_result(total, failed)
    if total.zero?
      flash[:info] = t('access_grid.messages.no_changes')
    elsif failed.empty?
      flash[:success] = t('access_grid.messages.saved', count: total)
    else
      codes = params.fetch(:repo_codes, {}).to_unsafe_h
      flash[:error] = t('access_grid.messages.partial_failure',
                        saved: total - failed.size, total: total,
                        repos: failed.map { |id| codes[id] || id }.join(', '))
    end
  end

  def all_users
    users = []
    page = 1
    loop do
      result = JSONModel::HTTP.get_json('/users', page: page, page_size: 100)
      users.concat(result['results'])
      break if result['this_page'] >= result['last_page']

      page += 1
    end
    users
  end

  def fetch_user
    user = JSONModel::HTTP.get_json("/users/#{params[:id].to_i}")

    if user.nil?
      flash[:error] = t('access_grid.messages.not_found')
    elsif user['is_admin'] || user['is_system_user']
      flash[:error] = t('access_grid.messages.not_required')
    else
      return user
    end

    redirect_to action: :index
    nil
  end

  # Builds:
  #   @grid_repos  [{ 'id', 'repo_code', 'name', ... }] sorted by code
  #   @group_codes   column order
  #   @by_code       { repo_id => { group_code => group } }
  #   @membership    { repo_id => [group URIs the user holds] }
  #   @added         { group_code => { base:, added: } } for header tooltips
  def load_grid
    load_repos_and_groups
    @membership = @grid_repos.to_h do |repo|
      id = repo['id']
      [id, (JSONModel::HTTP.get_json("/repositories/#{id}/users/#{params[:id].to_i}") || {})['groups'] || []]
    end

    reference = AccessGrid.reference(@groups, repo_codes)
    @group_codes = reference[:codes]
    @added = AccessGrid.added_permissions(reference[:codes], reference[:permissions])
    @by_code = @groups.transform_values { |gs| gs.to_h { |g| [g['group_code'], g] } }
  end

  def load_repos_and_groups
    @grid_repos = JSONModel::HTTP.get_json('/repositories')
                                 .map { |r| r.merge('id' => r['uri'].split('/').last) }
                                 .sort_by { |r| r['repo_code'].to_s.downcase }
    @groups = @grid_repos.to_h { |repo| [repo['id'], JSONModel::HTTP.get_json("/repositories/#{repo['id']}/groups") || []] }
  end

  def repo_codes
    @grid_repos.to_h { |r| [r['id'], r['repo_code']] }
  end

  # Same call core's UsersController#update_groups makes, with an explicit
  # repo instead of the session's. Replaces the user's groups in that repo.
  def save_groups(repo_id, uris)
    response = JSONModel::HTTP.post_form(URI("/users/#{params[:id].to_i}/groups"),
                                         'groups[]' => uris,
                                         :remove_groups => uris.empty?,
                                         :repo_id => repo_id)
    response.code == '200'
  rescue StandardError => e
    Rails.logger.error("access_grid: saving groups for repo #{repo_id} failed: #{e.message}")
    false
  end
end
