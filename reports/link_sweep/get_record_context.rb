require 'archivesspace/client'
require 'csv'
require_relative '../../helper_methods.rb'

triage = ARGV[0] || "link_triage.csv"
out = ARGV[1] || "record_context.csv"
@client = aspace_login

uris = CSV.read(triage, headers: true, encoding: "UTF-8").map { |row| row["record_uri"] }.uniq.grep(%r{\A/repositories/})
records = batch_get_records_by_uris(uris)
puts "#{Time.now} fetched #{records.size} of #{uris.size} records"

context = records.to_h do |uri, record|
  linked = case record["jsonmodel_type"]
           when "digital_object" then record["linked_instances"].to_a.map { |instance| instance["ref"] }
           else []
           end
  collection = case record["jsonmodel_type"]
               when "resource" then [uri]
               when "archival_object" then [record.dig("resource", "ref")]
               when "digital_object" then record["collection"].to_a.map { |c| c["ref"] }
               when "accession" then record["related_resources"].to_a.map { |r| r["ref"] }
               end
  [uri, { linked: linked.compact, collection: collection.to_a.compact }]
end

linked_aos = context.values.flat_map { |c| c[:linked] }.grep(%r{/archival_objects/}).uniq
batch_get_records_by_uris(linked_aos).each do |uri, ao|
  context.each_value { |c| c[:collection] |= [ao.dig("resource", "ref")] if c[:linked].include?(uri) }
end

collections = context.values.flat_map { |c| c[:collection] }.uniq
ead_ids = batch_get_records_by_uris(collections).transform_values { |resource| resource["ead_id"] }

CSV.open(out, "w", write_headers: true, headers: %w[record_uri linked_object_uri collection_uri ead_id]) do |csv|
  context.each do |uri, c|
    csv << [uri, c[:linked].join("; "), c[:collection].join("; "), c[:collection].map { |r| ead_ids[r] }.compact.join("; ")]
  end
end

puts "#{Time.now} done, context in #{out}"
