require 'archivesspace/client'
require 'csv'
require_relative '../../helper_methods.rb'

triage = ARGV[0] || "link_triage.csv"
out = ARGV[1] || "unpublished_targets.csv"
FINDING_AID = %r{findingaids\.princeton\.edu/(?:catalog/([\w-]+?)(?:_([\w-]+))?|collections/([\w.]+)/([\w-]+))/?(?:[?#]|\z)}
@client = aspace_login

def normalize(eadid)
  eadid.to_s.strip.tr(".", "-").downcase
end

def target_of(row)
  [row["final_url"], row["url"]].compact.each do |url|
    match = url.match(FINDING_AID)
    next unless match

    return match[1] ? [match[1], match[2]] : [match[3], match[4]]
  end
  nil
end

rows = CSV.read(triage, headers: true, encoding: "UTF-8").map { |row| [row, target_of(row)] }.select { |_, target| target }
puts "#{Time.now} #{rows.size} rows link to finding aid pages"

resources = {}
get_all_repo_uris.each do |repo|
  get_all_records_of_type_in_repo("resources", get_repo_id_from_uri(repo)).each { |r| resources[normalize(r["ead_id"])] = r }
end

def component(resource, cid)
  repo = resource["repository"]["ref"]
  [cid, "#{resource['ead_id']}_#{cid}"].each do |ref_id|
    found = @client.get("#{repo}/find_by_id/archival_objects", { query: { "ref_id[]" => ref_id } }).parsed["archival_objects"].to_a
    return @client.get(found.first["ref"]).parsed if found.any?
  end
  nil
end

CSV.open(out, "w", write_headers: true, headers: %w[record_uri url target_uri target_published reason]) do |csv|
  rows.each do |row, (eadid, cid)|
    resource = resources[normalize(eadid)]
    if resource.nil?
      csv << [row["record_uri"], row["url"], "", "", "no resource with ead_id #{eadid}"]
      next
    end
    if cid.nil?
      csv << [row["record_uri"], row["url"], resource["uri"], resource["publish"], resource["publish"] ? "resource published" : "resource unpublished"]
      next
    end
    ao = component(resource, cid)
    if ao.nil?
      csv << [row["record_uri"], row["url"], resource["uri"], "", "no component #{cid} in #{resource['ead_id']}"]
      next
    end
    reasons = []
    reasons << "component unpublished" unless ao["publish"]
    reasons << "has unpublished ancestor" if ao["has_unpublished_ancestor"]
    reasons << "resource unpublished" unless resource["publish"]
    csv << [row["record_uri"], row["url"], ao["uri"], reasons.empty?, reasons.empty? ? "component published" : reasons.join("; ")]
  end
end

puts "#{Time.now} done, see #{out}"
