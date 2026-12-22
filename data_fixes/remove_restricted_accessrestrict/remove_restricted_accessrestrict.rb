require 'archivesspace/client'
require 'json'
require 'fileutils'
require_relative '../../helper_methods.rb'

aspace_login
abort "Refusing to run as #{ENV['ASPACE_USER']}" if %w[alma_admin admin].include?(ENV['ASPACE_USER'])

puts "Process started: #{Time.now}"

eadid = ARGV[0] || 'C1449'
revision_text = 'removed outdated restriction notes (aspace_helpers #877)'
backup_dir = File.join(__dir__, "backup_#{eadid}_#{Time.now.strftime('%Y%m%d%H%M%S')}")
FileUtils.mkdir_p(backup_dir)

search = @client.get('search', query: { q: "identifier:#{eadid}", type: ['resource'], page: 1 }).parsed
resource_uris = search['results'].select { |r| r['identifier'] == eadid }.map { |r| r['uri'] }.uniq
abort "Expected one resource for #{eadid}, found #{resource_uris}" unless resource_uris.size == 1
resource_uri = resource_uris.first

def tree_children(resource_uri, parent_uri, waypoints)
  (0...waypoints).flat_map do |offset|
    query = { offset: offset }
    query[:parent_node] = parent_uri if parent_uri
    @client.get("#{resource_uri}/tree/waypoint", query: query).parsed
  end
end

def walk_tree(resource_uri, parent_uri, waypoints, uris = [])
  tree_children(resource_uri, parent_uri, waypoints).each do |child|
    uris << child['uri']
    next unless child['child_count'].to_i.positive?

    node = @client.get("#{resource_uri}/tree/node", query: { node_uri: child['uri'] }).parsed
    walk_tree(resource_uri, child['uri'], node['waypoints'], uris)
  end
  uris
end

def restricted_note?(note)
  note['type'] == 'accessrestrict' &&
    note.dig('rights_restriction', 'local_access_restriction_type') == ['Restricted']
end

root = @client.get("#{resource_uri}/tree/root").parsed
uris = [resource_uri] + walk_tree(resource_uri, nil, root['waypoints']).uniq
puts "#{eadid}: #{resource_uri}, #{uris.size - 1} archival objects"

removed = 0
uris.each do |uri|
  record = @client.get(uri).parsed
  next unless record['notes'].any? { |note| restricted_note?(note) }

  File.write(File.join(backup_dir, "#{uri.tr('/', '_')}.json"), JSON.pretty_generate(record))
  count = record['notes'].count { |note| restricted_note?(note) }
  record['notes'].reject! { |note| restricted_note?(note) }
  post = @client.post(uri, record)
  if post.status_code == 200
    removed += count
    puts "#{uri}: removed #{count}"
  else
    puts "#{uri}: FAILED #{post.status_code} #{post.body}"
  end
rescue StandardError => e
  puts "#{uri}: ERROR #{e.class}: #{e.message}"
end

resource = @client.get(resource_uri).parsed
add_resource_revision_statement(resource, revision_text)
post = @client.post(resource_uri, resource)
puts "#{resource_uri}: revision statement #{post.status_code}"

remaining = uris.sum { |uri| @client.get(uri).parsed['notes'].count { |note| restricted_note?(note) } }
puts "Removed #{removed} notes; #{remaining} Restricted accessrestrict notes remain"
puts "Process ended: #{Time.now}"
