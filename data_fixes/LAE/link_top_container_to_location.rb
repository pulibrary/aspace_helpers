require 'archivesspace/client'
require 'active_support/all'
require 'json'
require 'csv'
require_relative '../../helper_methods.rb'

# ---- Configuration: edit these per run, then nothing else needs to change ----
ENVIRONMENT = :staging # :staging or :production
LOCATION_URI = "/locations/23658".freeze # rcpxr / scarcpxr -- ReCAP, Rare Books Remote Archival
CONTAINER_TYPE = "box".freeze # only touch containers of this type; nil for all
SKIP_IF_SET = true # leave containers that already have a location alone
BATCH_SIZE = 25
LOG_PATH = "/Users/heberleinr/Documents/aspace_helpers/data_fixes/LAE/AI_experiment/add_inventory/box_locations_log.csv".freeze
# Collections to process: [repo_id, resource_uri]. Smallest first, so a bad run
# surfaces on 2 containers rather than 86.
COLLECTIONS = [
  [13, "/repositories/13/resources/4463"], # SPA001   2 boxes
  [13, "/repositories/13/resources/4465"], # SPA003  13 boxes
  [13, "/repositories/13/resources/4462"], # POR001  41 boxes
  [13, "/repositories/13/resources/4464"], # SPA002  56 boxes + 13 created
  [8,  "/repositories/8/resources/4461"]   # LAE120  86 boxes +  8 created
].freeze
# --------------------------------------------------------------------------

ENVIRONMENT == :production ? aspace_login : aspace_staging_login

puts "Process started: #{Time.now} (environment: #{ENVIRONMENT}, location: #{LOCATION_URI})"

# Every top_container linked to a resource, fully fetched so we can filter on
# type and on whether a location is already present.
def containers_for(repo, resource_uri)
  # NOTE: this endpoint ignores page/page_size -- every page returns the full
  # result set. So fetch once and dedupe; paginating would process each
  # container as many times as there are notional pages.
  result = @client.get("/repositories/#{repo}/top_containers/search",
                       { query: { "q" => "collection_uri_u_sstr:\"#{resource_uri}\"", "page" => 1 } }).parsed
  uris = (result.dig('response', 'docs') || []).map { |d| d['uri'] }.uniq
  found = result.dig('response', 'numFound').to_i
  warn "  WARNING: #{resource_uri} numFound=#{found} but got #{uris.length} uris" if found != uris.length
  uris.map { |u| @client.get(u).parsed }
end

log = CSV.open(LOG_PATH, "w")
log << %w[repo resource container_uri indicator barcode status]

COLLECTIONS.each do |repo, resource_uri|
  records = containers_for(repo, resource_uri)
  targets = records.select do |r|
    next false if CONTAINER_TYPE && r['type'].to_s != CONTAINER_TYPE
    next false if SKIP_IF_SET && (r['container_locations'] || []).any?

    true
  end
  skipped = records.length - targets.length
  puts "#{resource_uri}: #{records.length} containers, #{targets.length} to update, #{skipped} skipped"

  targets.each_slice(BATCH_SIZE) do |slice|
    ids = slice.map { |r| r['uri'].split('/').last }
    query = ids.map { |i| "ids[]=#{i}" }.join('&')
    uri = "/repositories/#{repo}/top_containers/batch/location?#{query}&location_uri=#{LOCATION_URI}"

    begin
      post = @client.post(uri, {})
      ok = post.status_code == 200 && !post.body.to_s.downcase.include?('error')
      slice.each do |r|
        log << [repo, resource_uri, r['uri'], r['indicator'], r['barcode'],
                ok ? 'updated' : "ERROR: #{post.body}"]
      end
      puts "  #{ids.length} containers -> #{ok ? 'ok' : "ERROR #{post.body.to_s[0, 120]}"}"
    rescue StandardError => e
      slice.each do |r|
        log << [repo, resource_uri, r['uri'], r['indicator'], r['barcode'], "EXCEPTION: #{e.class}: #{e.message}"]
      end
      puts "  #{ids.length} containers -> EXCEPTION #{e.class}: #{e.message}"
    end
  end
end

log.close
puts "Log written to #{LOG_PATH}"
puts "Process finished: #{Time.now}"
