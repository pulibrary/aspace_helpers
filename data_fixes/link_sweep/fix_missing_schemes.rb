require 'archivesspace/client'
require 'csv'
require 'json'
require 'net/http'
require_relative '../../helper_methods.rb'

triage = ARGV[0] || "../../reports/link_sweep/link_triage.csv"
log = ARGV[1] || "fix_missing_schemes_log.csv"
write = ENV["WRITE"] == "1"
@client = ENV["STAGING"] == "1" ? aspace_staging_login : aspace_login

def new_url(old)
  case old
  when "library.princeton.edu" then "https://library.princeton.edu"
  when %r{\Afindingaids\.princeton\.edu/collections/([\w.]+)/(c\d+)\z}
    "https://findingaids.princeton.edu/catalog/#{Regexp.last_match(1).tr('.', '-')}_#{Regexp.last_match(2)}"
  end
end

def resolves?(url, limit = 10)
  uri = URI(url)
  limit.times do
    response = Net::HTTP.get_response(uri)
    return response.code == "200" unless response.is_a?(Net::HTTPRedirection)

    uri = URI.join(uri.to_s, response["location"])
  end
  false
end

def replace_hrefs(node, old, new)
  case node
  when Hash
    total = 0
    node.each_key do |key|
      node[key], count = replace_hrefs(node[key], old, new)
      total += count
    end
    [node, total]
  when Array
    total = 0
    node.map! do |value|
      value, count = replace_hrefs(value, old, new)
      total += count
      value
    end
    [node, total]
  when String
    pattern = /href=(["'])#{Regexp.escape(old)}\1/
    [node.gsub(pattern) { "href=#{Regexp.last_match(1)}#{new}#{Regexp.last_match(1)}" }, node.scan(pattern).size]
  else
    [node, 0]
  end
end

def remaining(notes, old)
  replace_hrefs(Marshal.load(Marshal.dump(notes)), old, "")[1]
end

fixes = Hash.new { |hash, key| hash[key] = {} }
CSV.foreach(triage, headers: true, encoding: "UTF-8") do |row|
  next unless row["category"] == "missing_scheme" && row["field"].start_with?("note.")

  target = new_url(row["url"])
  fixes[row["record_uri"]][row["url"]] = target if target
end

targets = fixes.values.flat_map(&:values).uniq
bad_targets = targets.reject { |url| resolves?(url) }
puts "#{Time.now} #{write ? 'WRITE' : 'DRY RUN'} against #{@config.base_uri} as #{@config.username}"
puts "#{fixes.size} records, #{targets.size} target URLs, #{bad_targets.size} do not resolve"
bad_targets.each { |url| puts "  does not resolve: #{url}" }

CSV.open(log, "w", write_headers: true, headers: %w[record_uri old_url new_url replacements status]) do |csv|
  fixes.each do |uri, mapping|
    record = @client.get(uri).parsed
    changed = 0
    replaced = []
    mapping.each do |old, new|
      if bad_targets.include?(new)
        csv << [uri, old, new, 0, "skipped: target does not resolve"]
        next
      end
      record["notes"], count = replace_hrefs(record["notes"], old, new)
      changed += count
      replaced << old if count.positive?
      status = write ? "replaced" : "dry run"
      status = "not found in record" if count.zero?
      csv << [uri, old, new, count, status]
    end
    next unless write && changed.positive?

    response = @client.post(uri, record)
    after = @client.get(uri).parsed
    ok = response.status_code == 200 && replaced.all? { |old| remaining(after["notes"], old).zero? }
    csv << [uri, "", "", changed, ok ? "posted and verified" : "FAILED #{response.status_code}: #{response.body.to_s[0, 200]}"]
    csv.flush
  end
end

puts "#{Time.now} done, see #{log}"
