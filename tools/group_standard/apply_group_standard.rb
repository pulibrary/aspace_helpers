# frozen_string_literal: true

# Report on, or apply, our group normalization (group_standard.json).

require 'optparse'
require 'uri'
require_relative '../../helper_methods'
require_relative 'group_standard'

options = { fix: false, repo: nil, servers: [], remove_redundant: false }
OptionParser.new do |o|
  o.banner = 'Usage: apply_group_standard.rb --staging|--production [--fix] [--remove-redundant] [--repo CODE]'
  o.on('--staging', 'Use the staging server (aspace_staging_login)') { options[:servers] << :staging }
  o.on('--production', 'Use the production server (aspace_login)') { options[:servers] << :production }
  o.on('--fix', 'Apply the changes (asks for confirmation)') { options[:fix] = true }
  o.on('--remove-redundant', 'Also take users out of all but their highest standard group') do
    options[:remove_redundant] = true
  end
  o.on('--repo CODE', 'Limit to one repository code') { |c| options[:repo] = c }
end.parse!
abort 'Choose the server: --staging or --production (exactly one).' unless options[:servers].uniq.size == 1
server = options[:servers].first

def fetch_or_die(path, query = {})
  response = @client.get(path, query: query)
  abort "GET #{path} failed: HTTP #{response.status_code}" unless response.status_code == 200
  response.parsed
end

def all_users
  users = []
  page = 1
  loop do
    result = fetch_or_die('/users', page: page, page_size: 100)
    users.concat(result['results'])
    break if result['this_page'] >= result['last_page']

    page += 1
  end
  users
end

url_variable = server == :staging ? 'ASPACE_STAGING_URL' : 'ASPACE_URL'
[url_variable, 'ASPACE_USER', 'ASPACE_PASSWORD'].each do |name|
  abort "#{name} is not set in your environment (see the README on authenticating)." if ENV.fetch(name, '').empty?
end
begin
  server == :staging ? aspace_staging_login : aspace_login
rescue ArchivesSpace::AuthenticationError => e
  abort "Login failed: #{e.message}"
end
host = URI(@config.base_uri).host
puts "Server: #{host} (#{server}), user: #{@config.username}"

standard = GroupStandard.load_standard
repos = fetch_or_die('/repositories')
repos.select! { |r| r['repo_code'] == options[:repo] } if options[:repo]
abort "No repository with code #{options[:repo]}" if repos.empty?

groups_by_repo = repos.to_h do |repo|
  listing = fetch_or_die("#{repo['uri']}/groups")
  [repo['uri'], listing.map { |g| fetch_or_die(g['uri'], with_members: true) }]
end
active = all_users.to_h { |u| [u['username'], u['is_active_user'] != false] }

inputs = { standard: standard, repos: repos, groups_by_repo: groups_by_repo, active: active }
actions = GroupStandard.plan(**inputs)
redundant = GroupStandard.redundant_memberships(**inputs)
actions += GroupStandard.redundant_removals(**inputs) if options[:remove_redundant]

puts "\n#{repos.size} repositories checked.\n\n"
if actions.empty?
  puts 'Everything matches the standard.'
else
  actions.each { |a| puts GroupStandard.describe(a) }
  puts "\n#{actions.size} changes needed."
end

if redundant.any? && !options[:remove_redundant]
  puts "\nFor information (not changed): users in several standard groups in one repository."
  puts 'Only the highest group matters once the groups are nested. --remove-redundant takes them out of the others.'
  redundant.each { |r| puts "  #{r[:repo]} #{r[:user]}: #{r[:groups].join(', ')}" }
end

exit if actions.empty? || !options[:fix]

print "\nType the server hostname (#{host}) to apply these #{actions.size} changes: "
abort 'Not confirmed; nothing changed.' unless $stdin.gets.to_s.strip == host

puts
results = GroupStandard.apply(@client, actions)
failures = results.count { |r| !r[:ok] }
puts "\nDone: #{results.size - failures} succeeded, #{failures} failed."
puts 'Run again without --fix to check the result.'
exit(failures.zero? ? 0 : 1)
