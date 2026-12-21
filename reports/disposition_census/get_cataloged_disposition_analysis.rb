require 'archivesspace/client'
require 'active_support/all'
require 'csv'
require 'set'
require_relative '../../helper_methods.rb'

# What would deleting the cataloged collections actually remove?
#
# These eleven collections have been cataloged individually in Alma and are
# maintained there. Their ArchivesSpace description is a second, unmaintained
# copy. This measures what disposal would remove, and in particular how many
# agent and subject records would be left referencing nothing -- which is the
# number that decides whether disposal is worth doing.
#
# Writes:
#   cataloged_collections.csv  per-collection counts by record type
#   cataloged_agent_uris.txt   distinct agents referenced across all eleven
#   cataloged_subject_uris.txt distinct subjects referenced
#   orphan_agents.csv          per agent, whether anything outside would still
#                              link to it after disposal
#
# Every call is a GET. Nothing is written to ArchivesSpace.
#
# Instance-wide totals for computing shares come from get_disposition_census.rb.

aspace_login
puts "Process started: #{Time.now}"

# Disposal candidates, confirmed by hand against the catalog, September 2026.
#
# Two routes onto this list. Most were cataloged individually in Alma, which is
# where their description is now maintained. WC059 is the other case: its
# material was merged into AC012, so its description is superseded by another
# ArchivesSpace resource rather than by Alma. Both leave an unmaintained second
# copy behind, so both warrant disposal, but they differ in where the material
# went and therefore in what the accession note has to say.
#
# The LAE, SPA and POR families are excluded from aspace2alma for unrelated
# reasons and are not disposal candidates.
# C0140, C1771, AC214 and AC364 were considered and set aside. All four are
# still published -- live public finding aids -- so disposing of them is a
# public-facing change rather than an internal cleanup, and C0140 alone carries
# 1,817 related accessions. They need their own conversation.
CATALOGED = %w[
  RBD1 RBD1.1 C0776 C0744.06 C0935 C1296 C0723.1-47 WC059
].freeze

BATCH_SIZE = 250

# Every archival object belonging to a resource.
#
# NOT ordered_records: that endpoint respects publish state and silently returns
# 0 for a wholly unpublished resource even when it has thousands of children,
# and ignores published_only=false. The staff search index includes unpublished
# records; validated against a full walk of repository 6 grouped by resource ref
# (RBD1 returns 5,170 either way).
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

# Every record linking to an agent, from the staff index field the staff
# interface's own linked-records view uses.
def linking_records(agent_uri)
  records = []
  page = 1
  loop do
    result = @client.get('/search', query: {
                           q: %(agent_uris:"#{agent_uri}"),
                           fields: %w[uri primary_type resource],
                           page: page,
                           page_size: BATCH_SIZE
                         }).parsed
    result['results'].to_a.each do |record|
      records << [record['uri'], Array(record['resource']).first]
    end
    break if page >= result['last_page'].to_i || result['results'].to_a.empty?

    page += 1
  end
  records
end

# --- 1. locate the collections ---------------------------------------------

puts 'Locating cataloged collections'
resources = get_resources_by_eadids(CATALOGED).flatten
found = resources.map { |r| r['ead_id'] }
missing = CATALOGED - found
abort "Could not find: #{missing.join(', ')}" if missing.any?

disposed_uris = resources.map { |r| r['uri'] }.to_set
puts "  found all #{resources.count}"

# --- 2. per-collection counts and the agent/subject union -------------------

union_agents = Set.new
union_subjects = Set.new
rows = []

HEADERS = %w[ead_id repo uri published archival_objects notes instances
             top_containers digital_objects linked_agents linked_subjects
             linked_events related_accessions title].freeze

CSV.open(File.join(__dir__, 'cataloged_collections.csv'), 'w',
         write_headers: true, headers: HEADERS) do |csv|
  resources.sort_by { |r| r['ead_id'] }.each do |resource|
    uri = resource['uri']
    repo = get_repo_id_from_uri(uri).split('/').first

    agents = Set.new
    subjects = Set.new
    events = Set.new
    digital_objects = Set.new
    top_containers = Set.new
    instances = 0
    notes = 0

    tally = lambda do |record|
      record['linked_agents'].to_a.each { |link| agents << link['ref'] }
      record['subjects'].to_a.each { |link| subjects << link['ref'] }
      record['linked_events'].to_a.each { |link| events << link['ref'] }
      notes += record['notes'].to_a.count
      record['instances'].to_a.each do |instance|
        instances += 1
        digital_objects << instance.dig('digital_object', 'ref') if instance['digital_object']
        container = instance.dig('sub_container', 'top_container', 'ref') ||
                    instance.dig('top_container', 'ref')
        top_containers << container if container
      end
    end

    tally.call(resource)
    ao_ids = archival_object_ids_for(uri, repo)
    ao_ids.each_slice(BATCH_SIZE) do |slice|
      paginate_endpoint(slice, slice.count, "/repositories/#{repo}/archival_objects", [])
        .each { |archival_object| tally.call(archival_object) }
    end

    union_agents.merge(agents)
    union_subjects.merge(subjects)

    row = [resource['ead_id'], repo, uri, resource['publish'], ao_ids.count, notes,
           instances, top_containers.count, digital_objects.count, agents.count,
           subjects.count, events.count, resource['related_accessions'].to_a.count,
           resource['title']]
    rows << row
    csv << row
    csv.flush
    puts format('  %-12s AOs=%-6d agents=%-5d subjects=%-5d containers=%-5d',
                resource['ead_id'], ao_ids.count, agents.count, subjects.count,
                top_containers.count)
  end
end

File.write(File.join(__dir__, 'cataloged_agent_uris.txt'), union_agents.to_a.sort.join("\n"))
File.write(File.join(__dir__, 'cataloged_subject_uris.txt'), union_subjects.to_a.sort.join("\n"))

sum_agents = rows.sum { |row| row[HEADERS.index('linked_agents')].to_i }
puts
puts format('Distinct agents across all %d: %d (sum of per-collection counts: %d)',
            rows.count, union_agents.count, sum_agents)
puts format('Distinct subjects: %d', union_subjects.count)

# --- 3. which agents would be left referencing nothing ----------------------

puts
puts "Checking back-references for #{union_agents.count} agents"
would_orphan = 0
checked = 0
errors = 0

CSV.open(File.join(__dir__, 'orphan_agents.csv'), 'w',
         write_headers: true,
         headers: %w[agent_uri agent_type total_links links_inside links_outside would_orphan]) do |csv|
  union_agents.to_a.sort.each do |agent_uri|
    begin
      records = linking_records(agent_uri)
    rescue StandardError => e
      errors += 1
      puts "  #{agent_uri}: #{e.class} #{e.message.to_s[0, 60]}"
      next
    end

    inside, outside = records.partition do |uri, resource_uri|
      disposed_uris.include?(uri) || disposed_uris.include?(resource_uri)
    end
    orphan = outside.empty? && records.any?
    would_orphan += 1 if orphan
    checked += 1

    csv << [agent_uri, agent_uri[%r{/agents/([^/]+)/}, 1], records.count,
            inside.count, outside.count, orphan]
    csv.flush
    puts "  #{checked}/#{union_agents.count} checked, #{would_orphan} would orphan" if (checked % 500).zero?
  end
end

orphan_rows = CSV.read(File.join(__dir__, 'orphan_agents.csv'), headers: true)
unlinked = orphan_rows.count { |row| row['total_links'].to_i.zero? }

puts
puts 'What disposal would remove'
puts '-' * 66
puts format('  collections                                   %6d', rows.count)
puts format('  archival objects                              %6d', rows.sum { |row| row[HEADERS.index('archival_objects')].to_i })
puts format('  top containers (distinct per collection)      %6d', rows.sum { |row| row[HEADERS.index('top_containers')].to_i })
puts format('  digital objects                               %6d', rows.sum { |row| row[HEADERS.index('digital_objects')].to_i })
puts
puts format('  agents referenced                             %6d', union_agents.count)
puts format('    would be left referencing nothing           %6d  (%.1f%% of those referenced)',
            would_orphan, 100.0 * would_orphan / [union_agents.count, 1].max)
puts format('    still linked elsewhere, so retained         %6d', union_agents.count - would_orphan - unlinked)
puts format('    already linked to nothing                   %6d', unlinked)
puts
puts 'Orphans by agent type:'
orphan_rows.group_by { |row| row['agent_type'] }
           .sort_by { |_type, group| -group.count }
           .each do |type, group|
  puts format('  %-24s %6d referenced, %6d would orphan',
              type, group.count, group.count { |row| row['would_orphan'] == 'true' })
end
puts
puts "errors: #{errors}" if errors.positive?
puts "Process finished: #{Time.now}"
