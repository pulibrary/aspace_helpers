require 'archivesspace/client'
require 'csv'
require 'json'
require_relative '../../helper_methods.rb'

candidates = ENV["CANDIDATES"] || "../../reports/link_sweep/link_candidates.csv"
write = ENV["WRITE"] == "1"
staging = ENV["STAGING"] == "1"
log = ARGV[0] || "#{staging ? 'staging' : 'production'}_#{write ? 'write' : 'dry_run'}_log_diglib_#{Time.now.strftime('%Y%m%d%H%M%S')}.csv"
@client = staging ? aspace_staging_login : aspace_login

OLD_URL = "http://diglib.princeton.edu/ead/".freeze
NEW_URL = "https://findingaids.princeton.edu".freeze
SENTENCE = /(Princeton University Library[’']s) Finding Aids Site at #{Regexp.escape(OLD_URL)}/
SENTENCE_NEW = "\\1 <extref href='#{NEW_URL}'>Finding Aids Site</extref>".freeze
HREF = /(href=)(["'])#{Regexp.escape(OLD_URL)}\2/

def fix(node)
  case node
  when Hash
    total = 0
    node.each_key do |key|
      node[key], count = fix(node[key])
      total += count
    end
    [node, total]
  when Array
    total = 0
    node.map! do |value|
      value, count = fix(value)
      total += count
      value
    end
    [node, total]
  when String
    count = node.scan(SENTENCE).size + node.scan(HREF).size
    [node.gsub(SENTENCE, SENTENCE_NEW).gsub(HREF) { "#{Regexp.last_match(1)}#{Regexp.last_match(2)}#{NEW_URL}#{Regexp.last_match(2)}" }, count]
  else
    [node, 0]
  end
end

def remaining(notes)
  fix(Marshal.load(Marshal.dump(notes)))[1]
end

uris = []
CSV.foreach(candidates, headers: true, encoding: "UTF-8") do |row|
  uris << row["record_uri"] if row["field"].start_with?("note.") && row["content"].to_s.include?(OLD_URL)
end
uris.uniq!

puts "#{Time.now} #{write ? 'WRITE' : 'DRY RUN'} against #{@config.base_uri} as #{@config.username}"
puts "#{uris.size} records mention #{OLD_URL}"

CSV.open(log, "w", write_headers: true, headers: %w[record_uri old_url new_url replacements status]) do |csv|
  uris.each do |uri|
    record = @client.get(uri).parsed
    record["notes"], count = fix(record["notes"])
    status = write ? "replaced" : "dry run"
    status = "not found in record" if count.zero?
    csv << [uri, OLD_URL, NEW_URL, count, status]
    next unless write && count.positive?

    response = @client.post(uri, record)
    ok = response.status_code == 200 && remaining(@client.get(uri).parsed["notes"]).zero?
    csv << [uri, "", "", count, ok ? "posted and verified" : "FAILED #{response.status_code}: #{response.body.to_s[0, 200]}"]
    csv.flush
  end
end

puts "#{Time.now} done, see #{log}"
