require 'archivesspace/client'
require 'csv'
require_relative '../../helper_methods.rb'

REPO_CODES = %w[lae sppe].freeze
MICROFILM = /microfilm/i

aspace_login()
puts "Process started: #{Time.now} against #{ENV.fetch('ASPACE_URL', nil)}"

repos = @client.get('/repositories').parsed
targets = repos.select { |repo| REPO_CODES.include?(repo['repo_code'].to_s.downcase) }
missing = REPO_CODES - targets.map { |repo| repo['repo_code'].to_s.downcase }
unless missing.empty?
  puts "No repository with code #{missing.join(', ')}. Available: #{repos.map { |repo| repo['repo_code'] }.join(', ')}"
  exit 1
end

rows = []
types = Hash.new(0)
left_empty = []
no_extents = []

targets.each do |repo|
  repo_id = get_repo_id_from_uri(repo['uri'])
  resources = get_all_records_of_type_in_repo('resources', repo_id)
  puts "#{repo['repo_code']}: #{resources.count} resources"

  resources.each do |resource|
    extents = resource['extents'] || []
    flagged = extents.map do |extent|
      [extent['extent_type'], extent['container_summary'], extent['physical_details']].compact.any? { |text| text.match?(MICROFILM) }
    end
    remaining = flagged.count(false)
    no_extents << resource['ead_id'] if extents.empty?
    left_empty << resource['ead_id'] if extents.any? && flagged.any? && remaining.zero?

    extents.each_with_index do |extent, index|
      types["#{repo['repo_code']} | #{extent['extent_type']}#{' | MICROFILM' if flagged[index]}"] += 1
      rows << [
        repo['repo_code'], resource['ead_id'], resource['uri'], resource['title'], resource['publish'],
        index, extent['portion'], extent['number'], extent['extent_type'],
        extent['container_summary'], extent['physical_details'], extent['dimensions'],
        flagged[index], extents.count, remaining
      ]
    end
  end
end

filename = "#{__dir__}/microfilm_extents_#{Time.now.strftime('%Y%m%d')}.csv"
CSV.open(filename, 'w') do |csv|
  csv << %w[repo eadid uri title published extent_index portion number extent_type container_summary physical_details dimensions microfilm extent_count non_microfilm_extent_count]
  rows.each { |row| csv << row }
end

puts "\nExtent types (repo | type | flag): count"
types.sort.each { |key, count| puts "  #{key}: #{count}" }
puts "\nCollections with microfilm extents: #{rows.select { |row| row[12] }.map { |row| row[1] }.uniq.count}"
puts "Collections left with no extent after removal (#{left_empty.count}): #{left_empty.join(', ')}"
puts "Collections with no extent already (#{no_extents.count}): #{no_extents.join(', ')}"
puts "Wrote #{filename}"
puts "Process ended: #{Time.now}"
