require 'archivesspace/client'
require 'json'
require 'csv'
require_relative '../../helper_methods.rb'

aspace_login
$stdout.sync = true

puts "Process started: #{Time.now}"

output_file = "folder_file_indicators_#{Time.now.strftime('%Y%m%d')}.csv"
pattern = /folder|file|oversize|\bos\b/i

def linked_archival_objects(repo_uri, container_uri)
  docs = []
  page = 1
  loop do
    response = @client.get("#{repo_uri}/search", query: {
                             q: "top_container_uri_u_sstr:\"#{container_uri}\"",
      'type[]' => 'archival_object',
      page: page,
      page_size: 250
                           }).parsed
    docs.concat(response['results'])
    break if page >= response['last_page'].to_i

    page += 1
  end
  docs.uniq { |doc| doc['uri'] }.map do |doc|
    { 'uri' => doc['uri'], 'resource' => JSON.parse(doc['json']).dig('resource', 'ref') }
  end
end

def collection_for(container, resource_uri)
  match = container['collection'].find { |c| c['ref'] == resource_uri } if resource_uri
  match ||= container['collection'].first if container['collection'].size == 1 && resource_uri.nil?
  if match
    [match['identifier'], match['display_string']]
  elsif resource_uri
    resource = get_record_cached(resource_uri)
    [[resource['id_0'], resource['id_1'], resource['id_2'], resource['id_3']].compact.join('.'), resource['title']]
  else
    [container['collection'].map { |c| c['identifier'] }.join('; '), container['collection'].map { |c| c['display_string'] }.join('; ')]
  end
end

container_count = 0
row_count = 0

CSV.open(output_file, 'w',
         write_headers: true,
         headers: ['collection_number', 'collection_title', 'archival_object_uris', 'container_type', 'container_indicator', 'container_profile', 'location_code', 'container_uri']) do |row|
  get_all_repo_uris.each do |repo_uri|
    repo_id = get_repo_id_from_uri(repo_uri)
    ids = add_ids_to_array(repo_id, 'top_containers')
    puts "#{repo_uri}: scanning #{ids.count} top containers"
    containers = paginate_endpoint(ids, ids.count, "#{repo_uri}/top_containers", ['container_profile', 'container_locations'])
    matches = containers.select { |container| container['indicator'].to_s.match?(pattern) }
    puts "#{repo_uri}: #{matches.count} matches"

    matches.each do |container|
      container_count += 1
      profile = container.dig('container_profile', '_resolved', 'name')
      locations = container['container_locations'].select { |loc| loc['status'] == 'current' }
      location_code = locations.map { |loc| loc.dig('_resolved', 'classification') }.compact.join('; ')
      aos = linked_archival_objects(repo_uri, container['uri'])
      collections = aos.empty? ? [collection_for(container, nil)] : aos.map { |ao| collection_for(container, ao['resource']) }.uniq
      ao_uris = aos.map { |ao| ao['uri'] }
      ao_list = ao_uris.size > 3 ? "#{ao_uris.first(3).join('; ')}; ...and #{ao_uris.size - 3} additional archival object#{'s' unless ao_uris.size == 4}" : ao_uris.join('; ')
      row << [collections.map(&:first).join('; '), collections.map(&:last).join('; '), ao_list, container['type'], container['indicator'], profile, location_code, container['uri']]
      row_count += 1
    end
  end
end

puts "#{container_count} containers, #{row_count} rows written to #{output_file}"
puts "Process ended: #{Time.now}"
