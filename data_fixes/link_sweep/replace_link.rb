require 'archivesspace/client'
require 'csv'
require 'json'
require_relative '../../helper_methods.rb'

old_url = ENV.fetch("OLD")
new_url = ENV.fetch("NEW")
repo = ENV.fetch("REPO", nil)
triage = ENV["TRIAGE"] || "../../reports/link_sweep/link_triage.csv"
write = ENV["WRITE"] == "1"
staging = ENV["STAGING"] == "1"
log = ARGV[0] || "#{staging ? 'staging' : 'production'}_#{write ? 'write' : 'dry_run'}_log_#{Time.now.strftime('%Y%m%d%H%M%S')}.csv"
@client = staging ? aspace_staging_login : aspace_login

def replace_all(node, old, new)
  case node
  when Hash
    total = 0
    node.each_key do |key|
      node[key], count = replace_all(node[key], old, new)
      total += count
    end
    [node, total]
  when Array
    total = 0
    node.map! do |value|
      value, count = replace_all(value, old, new)
      total += count
      value
    end
    [node, total]
  when String
    pattern = %r{(?<![/\w])#{Regexp.escape(old)}(?![\w/?#=%-])}
    [node.gsub(pattern, new), node.scan(pattern).size]
  else
    [node, 0]
  end
end

uris = CSV.read(triage, headers: true, encoding: "UTF-8")
          .select { |row| row["url"] == old_url && (repo.nil? || row["repo_id"] == repo) }
          .map { |row| row["record_uri"] }.uniq

puts "#{Time.now} #{write ? 'WRITE' : 'DRY RUN'} against #{@config.base_uri} as #{@config.username}"
puts "#{old_url} -> #{new_url}, #{uris.size} records#{" in repository #{repo}" if repo}"

CSV.open(log, "w", write_headers: true, headers: %w[record_uri old_url new_url replacements status]) do |csv|
  uris.each do |uri|
    record = @client.get(uri).parsed
    record["notes"], count = replace_all(record["notes"], old_url, new_url)
    status = write ? "replaced" : "dry run"
    status = "not found in record" if count.zero?
    csv << [uri, old_url, new_url, count, status]
    next unless write && count.positive?

    response = @client.post(uri, record)
    remaining = replace_all(@client.get(uri).parsed["notes"], old_url, new_url)[1]
    ok = response.status_code == 200 && remaining.zero?
    csv << [uri, "", "", count, ok ? "posted and verified" : "FAILED #{response.status_code}: #{response.body.to_s[0, 200]}"]
    csv.flush
  end
end

puts "#{Time.now} done, see #{log}"
