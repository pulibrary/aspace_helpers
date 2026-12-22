require 'archivesspace/client'
require 'csv'
require 'json'
require 'net/http'
require 'nokogiri'
require 'open3'
require_relative '../../helper_methods.rb'

report = ENV["REPORT"] || "/Users/heberleinr/Documents/aspace_helpers/data_fixes/LAE/final_report.xlsx"
repo = ENV["REPO"] || "8"
write = ENV["WRITE"] == "1"
staging = ENV["STAGING"] == "1"
log = ARGV[0] || "#{staging ? 'staging' : 'production'}_#{write ? 'write' : 'dry_run'}_log_pul_catalog_#{Time.now.strftime('%Y%m%d%H%M%S')}.csv"
@client = staging ? aspace_staging_login : aspace_login

PUL_CATALOG = %r{(href=\\?["'])(https?://arks\.princeton\.edu/ark:/88435/[a-z0-9]+)(\\?["'][^>]*>\s*PUL catalog\s*</extref>)}i

def xlsx_part(path, part)
  out, = Open3.capture2("unzip", "-p", path, part) # nosemgrep: ruby.lang.security.dangerous-exec.dangerous-exec
  Nokogiri::XML(out).remove_namespaces!
end

def cell_value(cell, shared)
  value = cell.at_xpath("v")&.text || cell.at_xpath(".//t")&.text
  cell["t"] == "s" && value ? shared[value.to_i] : value
end

def xlsx_rows(path, sheet = 1)
  shared = xlsx_part(path, "xl/sharedStrings.xml").xpath("//si").map { |si| si.xpath(".//t").map(&:text).join }
  xlsx_part(path, "xl/worksheets/sheet#{sheet}.xml").xpath("//sheetData/row").map do |row|
    row.xpath("c").to_h { |c| [c["r"][/\A[A-Z]+/], cell_value(c, shared)] }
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

def replace_links(node, new_url)
  case node
  when Hash
    total = 0
    node.each_key do |key|
      node[key], count = replace_links(node[key], new_url)
      total += count
    end
    [node, total]
  when Array
    total = 0
    node.map! do |value|
      value, count = replace_links(value, new_url)
      total += count
      value
    end
    [node, total]
  when String
    count = node.scan(PUL_CATALOG).size
    [node.gsub(PUL_CATALOG) { "#{Regexp.last_match(1)}#{new_url}#{Regexp.last_match(3)}" }, count]
  else
    [node, 0]
  end
end

mmsids = xlsx_rows(report)[2..].to_h { |row| [row["N"].to_s.strip, row["W"].to_s.strip] }.reject { |eadid, _| eadid.empty? }

resources = get_all_records_of_type_in_repo("resources", repo)
targets = resources.select { |resource| resource["notes"].to_json.match?(PUL_CATALOG) }

puts "#{Time.now} #{write ? 'WRITE' : 'DRY RUN'} against #{@config.base_uri} as #{@config.username}"
puts "#{targets.size} resources in repository #{repo} with ark links labeled PUL catalog"

CSV.open(log, "w", write_headers: true, headers: %w[record_uri ead_id old_url new_url replacements status]) do |csv|
  targets.each do |resource|
    uri = resource["uri"]
    eadid = resource["ead_id"].to_s.strip
    old_urls = resource["notes"].to_json.scan(PUL_CATALOG).map { |match| match[1] }.uniq.join("; ")
    mmsid = mmsids[eadid]
    if mmsid.nil? || mmsid.empty?
      csv << [uri, eadid, old_urls, "", 0, mmsid.nil? ? "skipped: eadid not in report" : "skipped: no mmsid in column W"]
      next
    end
    new_url = "https://catalog.princeton.edu/catalog/#{mmsid}"
    unless resolves?(new_url)
      csv << [uri, eadid, old_urls, new_url, 0, "skipped: catalog link does not resolve"]
      next
    end

    record = write ? @client.get(uri).parsed : resource
    record["notes"], count = replace_links(record["notes"], new_url)
    csv << [uri, eadid, old_urls, new_url, count, write ? "replaced" : "dry run"]
    next unless write && count.positive?

    response = @client.post(uri, record)
    remaining = @client.get(uri).parsed["notes"].to_json.scan(PUL_CATALOG).size
    ok = response.status_code == 200 && remaining.zero?
    csv << [uri, eadid, "", "", count, ok ? "posted and verified" : "FAILED #{response.status_code}: #{response.body.to_s[0, 200]}"]
    csv.flush
  end
end

puts "#{Time.now} done, see #{log}"
