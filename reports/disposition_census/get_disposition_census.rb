require 'archivesspace/client'
require 'active_support/all'
require 'csv'
require 'set'
require_relative '../../helper_methods.rb'

# Record census supporting the ArchivesSpace disposition recommendation.
#
# Writes three CSVs alongside this script:
#
#   instance_totals.csv        every top-level record type, instance-wide
#   instance_totals_by_repo.csv  the same, broken out by repository
#   excluded_collections.csv   one row per collection on the aspace2alma
#                              exclusion list, counted by record type
#
# and prints a summary showing the excluded collections as a share of the
# instance. Every call is a GET; nothing is written to ArchivesSpace.
#
# Counts come from all_ids listings and the records' own JSON rather than from
# the Solr index, so they reflect the database. "Records" means top-level
# records: notes, dates, extents and other sub-records are counted only where
# noted, since they have no independent existence.
#
# Rows are written per collection as they finish, so an interrupted run still
# leaves usable output.

aspace_login
puts "Process started: #{Time.now}"

# Collections excluded from aspace2alma, from the regex at
# send_marcxml_to_alma_job.rb:233. Matched against both the resource identifier
# (id_0, which feeds MARC 099$a and is what the regex actually tests) and
# ead_id, so the report can show whether the two agree.
EXCLUSION_PATTERN = /\A(C0140|C1771|AC214|AC364|C0744\.06|C0935|C1296|WC059|RBD1|RBD1\.1|C0723\.1-47|LAE\d+|SPA\d+|POR\d+)\z/

# The individually named collections, so the report can say which it failed to
# find. LAE/SPA/POR are families and are reported by count instead.
EXCLUSION_LITERALS = %w[
  C0140 C1771 AC214 AC364 C0744.06 C0935 C1296 WC059 RBD1 RBD1.1 C0723.1-47
].freeze
EXCLUSION_FAMILIES = %w[LAE SPA POR].freeze

# Record types held globally rather than per repository.
GLOBAL_TYPES = {
  'agent_person' => '/agents/people',
  'agent_family' => '/agents/families',
  'agent_corporate_entity' => '/agents/corporate_entities',
  'agent_software' => '/agents/software',
  'subject' => '/subjects',
  'location' => '/locations',
  'container_profile' => '/container_profiles'
}.freeze

# Record types held per repository.
REPO_TYPES = %w[
  resources
  archival_objects
  accessions
  digital_objects
  digital_object_components
  events
  top_containers
  assessments
  classifications
].freeze

BATCH_SIZE = 250

# Return the ids of every archival object belonging to a resource.
#
# NOT ordered_records: that endpoint respects publish state and silently omits
# unpublished components, returning 0 for a wholly unpublished resource even
# when it has thousands of children. It ignores published_only=false too.
# The staff search index does include unpublished records. Its counts were
# validated against a full walk of repository 6's archival_objects grouped by
# resource ref -- RBD1 returns 5,170 by both methods.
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
    last_page = result['last_page'].to_i
    break if page >= last_page || result['results'].to_a.empty?

    page += 1
  end
  ids
end

# ---------------------------------------------------------------------------
# 1. instance totals
# ---------------------------------------------------------------------------

repo_ids = get_all_repo_uris.map { |uri| get_repo_id_from_uri(uri).to_i }.sort
puts "Repositories: #{repo_ids.join(', ')}"

totals = Hash.new(0)
per_repo = Hash.new { |hash, key| hash[key] = Hash.new(0) }

puts 'Counting global record types'
GLOBAL_TYPES.each do |type, endpoint|
  count = @client.get(endpoint, query: { all_ids: true }).parsed.count
  totals[type] = count
  puts format('  %-26s %8d', type, count)
end

puts 'Counting per-repository record types'
repo_ids.each do |repo|
  REPO_TYPES.each do |record_type|
    begin
      count = add_ids_to_array(repo, record_type).count
    rescue StandardError => e
      # Not every deployment enables every endpoint.
      puts "  repo #{repo}/#{record_type}: skipped (#{e.class})"
      next
    end
    per_repo[repo][record_type] = count
    totals[record_type] += count
  end
  puts format('  repo %-3d %s', repo,
              REPO_TYPES.map { |t| "#{t}=#{per_repo[repo][t]}" }.join(' '))
end

CSV.open('instance_totals.csv', 'w',
         write_headers: true,
         headers: %w[record_type count]) do |csv|
  totals.sort_by { |_type, count| -count }.each { |type, count| csv << [type, count] }
end

CSV.open('instance_totals_by_repo.csv', 'w',
         write_headers: true,
         headers: ['repo'] + REPO_TYPES) do |csv|
  repo_ids.each { |repo| csv << [repo] + REPO_TYPES.map { |t| per_repo[repo][t] } }
end

# ---------------------------------------------------------------------------
# 2. locate the excluded collections
# ---------------------------------------------------------------------------

puts 'Locating excluded collections'
targets = get_all_resource_records_for_institution.select do |resource|
  EXCLUSION_PATTERN.match?(resource['id_0'].to_s) ||
    EXCLUSION_PATTERN.match?(resource['ead_id'].to_s)
end

puts "  matched #{targets.count} resources"
targets.each do |resource|
  mismatch = resource['id_0'].to_s == resource['ead_id'].to_s ? '' : '   <- id_0 and ead_id differ'
  puts format('  %-12s ead_id=%-12s %s%s',
              resource['id_0'], resource['ead_id'], resource['title'].to_s[0, 44], mismatch)
end

matched_ids = targets.map { |resource| resource['id_0'].to_s }.to_set
missing = EXCLUSION_LITERALS.reject { |id| matched_ids.include?(id) }
puts "  no resource found for: #{missing.join(', ')}" if missing.any?
EXCLUSION_FAMILIES.each do |prefix|
  puts "  #{prefix}* family: #{matched_ids.count { |id| id.start_with?(prefix) }} resources"
end

# ---------------------------------------------------------------------------
# 3. linked-record counts per excluded collection
# ---------------------------------------------------------------------------

HEADERS = ['collection_id', 'ead_id', 'id_matches_eadid', 'repo', 'uri', 'published',
           'title', 'resources', 'archival_objects', 'notes', 'instances',
           'top_containers', 'digital_objects', 'linked_agents', 'linked_subjects',
           'linked_events', 'related_accessions', 'deaccessions'].freeze

rows = []

puts 'Counting linked records per collection'
CSV.open('excluded_collections.csv', 'w',
         write_headers: true,
         headers: HEADERS) do |csv|
  targets.each do |resource|
    uri = resource['uri']
    repo = get_repo_id_from_uri(uri).split('/').first
    puts "  #{resource['id_0']} (#{uri})"

    ao_ids = archival_object_ids_for(uri, repo)
    puts "    archival objects: #{ao_ids.count}"

    agents = Set.new
    subjects = Set.new
    digital_objects = Set.new
    top_containers = Set.new
    events = Set.new
    instances = 0
    notes = 0

    # Tally the resource itself and then each archival object. Batches are
    # discarded as they are counted so that a collection with tens of thousands
    # of components does not have to be held in memory at once.
    tally = lambda do |record|
      record['linked_agents'].to_a.each { |link| agents << link['ref'] }
      record['subjects'].to_a.each { |link| subjects << link['ref'] }
      record['linked_events'].to_a.each { |link| events << link['ref'] }
      notes += record['notes'].to_a.count
      record['instances'].to_a.each do |instance|
        instances += 1
        digital_objects << instance.dig('digital_object', 'ref') if instance['digital_object']
        top_container = instance.dig('sub_container', 'top_container', 'ref') ||
                        instance.dig('top_container', 'ref')
        top_containers << top_container if top_container
      end
    end

    tally.call(resource)
    ao_ids.each_slice(BATCH_SIZE) do |slice|
      paginate_endpoint(slice, slice.count, "/repositories/#{repo}/archival_objects", [])
        .each { |archival_object| tally.call(archival_object) }
    end

    row = [
      resource['id_0'],
      resource['ead_id'],
      resource['id_0'].to_s == resource['ead_id'].to_s,
      repo,
      uri,
      resource['publish'],
      resource['title'],
      1,
      ao_ids.count,
      notes,
      instances,
      top_containers.count,
      digital_objects.count,
      agents.count,
      subjects.count,
      events.count,
      resource['related_accessions'].to_a.count,
      resource['deaccessions'].to_a.count
    ]
    rows << row
    csv << row
    csv.flush
  end
end

# ---------------------------------------------------------------------------
# 4. share of the instance
# ---------------------------------------------------------------------------

# Which instance-wide total each per-collection count should be measured against.
SHARE_OF = {
  'resources' => ['resources'],
  'archival_objects' => ['archival_objects'],
  'top_containers' => ['top_containers'],
  'digital_objects' => ['digital_objects'],
  'linked_agents' => %w[agent_person agent_family agent_corporate_entity agent_software],
  'linked_subjects' => ['subject'],
  'linked_events' => ['events']
}.freeze

summary = SHARE_OF.map do |key, total_keys|
  index = HEADERS.index(key)
  excluded = rows.sum { |row| row[index].to_i }
  total = total_keys.sum { |type| totals[type] }
  share = total.positive? ? ((excluded.to_f / total) * 100).round(1) : 0.0
  [key, excluded, total, share]
end

CSV.open('share_of_instance.csv', 'w',
         write_headers: true,
         headers: %w[record_type excluded_collections instance_total pct_of_instance]) do |csv|
  summary.each { |line| csv << line }
end

puts
puts 'Instance totals by record type'
puts '-' * 62
totals.sort_by { |_type, count| -count }.each do |type, count|
  puts format('  %-28s %12s', type, ActiveSupport::NumberHelper.number_to_delimited(count))
end

puts
puts "Excluded collections (#{rows.count} resources) as a share of the instance"
puts '-' * 62
puts format('  %-20s %12s %12s %10s', 'record type', 'excluded', 'instance', 'share')
summary.each do |key, excluded, total, share|
  puts format('  %-20s %12s %12s %9s%%', key, excluded, total, share)
end

mismatches = rows.reject { |row| row[HEADERS.index('id_matches_eadid')] }
if mismatches.any?
  puts
  puts 'Collections where id_0 and ead_id differ:'
  mismatches.each { |row| puts "  #{row[0]}  ead_id=#{row[1]}" }
end

puts
puts "Process finished: #{Time.now}"
