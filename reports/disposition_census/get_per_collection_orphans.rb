require 'archivesspace/client'
require 'active_support/all'
require 'csv'
require 'set'
require_relative '../../helper_methods.rb'

# Attribute orphaned agents and subjects to individual collections.
#
# The orphan analyses work on the distinct union across all twelve collections:
# they establish that an authority record would be left referencing nothing, but
# not which collection it came from. This walks the collections again, building
# a map from each authority record to the collections that reference it, and
# intersects that with the orphan sets already computed.
#
# Two readings of "orphaned by collection X", and they differ:
#
#   attributable  authority records X references that are orphaned when ALL
#                 twelve are deleted. Sums to more than the set total, because
#                 a record shared between two collections is counted for both.
#
#   sole          authority records referenced by X and no other collection in
#                 the set, that are orphaned. These are the ones deleting X on
#                 its own would strand. Sums to less than the set total.
#
# Requires cataloged_collections.csv, orphan_agents.csv and orphan_subjects.csv.
# Writes per_collection_orphans.csv. Every call is a GET.

aspace_login
puts "Process started: #{Time.now}"

BATCH_SIZE = 250

def archival_object_ids_for(resource_uri, repo)
  ids = []
  page = 1
  loop do
    result = @client.get("/repositories/#{repo}/search", query: {
                           q: %(resource:"#{resource_uri}"),
                           type: ['archival_object'],
                           fields: ['uri'],
                           page: page,
                           page_size: BATCH_SIZE
                         }).parsed
    ids.concat(result['results'].to_a.map { |record| record['uri'][/\d+\z/].to_i })
    break if page >= result['last_page'].to_i || result['results'].to_a.empty?

    page += 1
  end
  ids
end

def orphan_set(filename, key)
  CSV.read(File.join(__dir__, filename), headers: true)
     .select { |row| row['would_orphan'] == 'true' }
     .map { |row| row[key] }
     .to_set
end

orphan_agents = orphan_set('orphan_agents.csv', 'agent_uri')
orphan_subjects = orphan_set('orphan_subjects.csv', 'subject_uri')
puts "Orphaned agents: #{orphan_agents.count}   orphaned subjects: #{orphan_subjects.count}"

collections = CSV.read(File.join(__dir__, 'cataloged_collections.csv'),
                       headers: true, encoding: 'UTF-8')

# authority uri -> set of eadids referencing it
agent_owners = Hash.new { |hash, key| hash[key] = Set.new }
subject_owners = Hash.new { |hash, key| hash[key] = Set.new }
per_collection = {}

collections.each do |collection|
  eadid = collection['ead_id']
  uri = collection['uri']
  repo = collection['repo']

  agents = Set.new
  subjects = Set.new

  collect = lambda do |record|
    record['linked_agents'].to_a.each { |link| agents << link['ref'] }
    record['subjects'].to_a.each { |link| subjects << link['ref'] }
  end

  collect.call(@client.get(uri).parsed)
  ao_ids = archival_object_ids_for(uri, repo)
  ao_ids.each_slice(BATCH_SIZE) do |slice|
    paginate_endpoint(slice, slice.count, "/repositories/#{repo}/archival_objects", [])
      .each { |archival_object| collect.call(archival_object) }
  end

  agents.each { |agent| agent_owners[agent] << eadid }
  subjects.each { |subject| subject_owners[subject] << eadid }
  per_collection[eadid] = { agents: agents, subjects: subjects }

  puts format('  %-12s agents=%-5d subjects=%-5d', eadid, agents.count, subjects.count)
end

rows = collections.map do |collection|
  eadid = collection['ead_id']
  agents = per_collection[eadid][:agents]
  subjects = per_collection[eadid][:subjects]

  attributable_agents = agents.count { |a| orphan_agents.include?(a) }
  attributable_subjects = subjects.count { |s| orphan_subjects.include?(s) }
  sole_agents = agents.count { |a| orphan_agents.include?(a) && agent_owners[a].size == 1 }
  sole_subjects = subjects.count { |s| orphan_subjects.include?(s) && subject_owners[s].size == 1 }

  [eadid, collection['archival_objects'], agents.count, attributable_agents, sole_agents,
   subjects.count, attributable_subjects, sole_subjects]
end

CSV.open(File.join(__dir__, 'per_collection_orphans.csv'), 'w',
         write_headers: true,
         headers: %w[ead_id archival_objects agents_referenced agents_orphaned_attributable
                     agents_orphaned_sole subjects_referenced subjects_orphaned_attributable
                     subjects_orphaned_sole]) do |csv|
  rows.sort_by { |row| -row[1].to_i }.each { |row| csv << row }
end

puts
puts format('%-12s %9s %9s %6s %10s %10s %6s', 'eadid', 'agents', 'orph(att)', 'sole', 'subjects', 'orph(att)', 'sole')
puts '-' * 72
rows.sort_by { |row| -row[1].to_i }.each do |row|
  puts format('%-12s %9s %9s %6s %10s %10s %6s', row[0], row[2], row[3], row[4], row[5], row[6], row[7])
end
puts '-' * 72
puts format('%-12s %9d %9d %6d %10d %10d %6d', 'TOTAL',
            rows.sum { |r| r[2] }, rows.sum { |r| r[3] }, rows.sum { |r| r[4] },
            rows.sum { |r| r[5] }, rows.sum { |r| r[6] }, rows.sum { |r| r[7] })
puts
puts "Distinct orphaned agents across the set:   #{orphan_agents.count}"
puts "Distinct orphaned subjects across the set: #{orphan_subjects.count}"
puts
shared_agents = agent_owners.count { |uri, owners| owners.size > 1 && orphan_agents.include?(uri) }
shared_subjects = subject_owners.count { |uri, owners| owners.size > 1 && orphan_subjects.include?(uri) }
puts "Orphaned agents shared by more than one collection:   #{shared_agents}"
puts "Orphaned subjects shared by more than one collection: #{shared_subjects}"
puts
puts "Process finished: #{Time.now}"
