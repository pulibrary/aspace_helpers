require 'archivesspace/client'
require 'csv'
require 'json'
require_relative '../../helper_methods.rb'

write = ENV["WRITE"] == "1"
staging = ENV["STAGING"] == "1"
log = ARGV[0] || "#{staging ? 'staging' : 'production'}_#{write ? 'write' : 'dry_run'}_log_bare_urls_#{Time.now.strftime('%Y%m%d%H%M%S')}.csv"
@client = staging ? aspace_staging_login : aspace_login

DEFAULT_LINKS = {
  "/agents/people/8395" => ["www.caratula.net"],
  "/repositories/3/resources/1565" => ["www.yale.edu/history"],
  "/repositories/6/archival_objects/468949" => ["www.muslimphilosophy.com"],
  "/repositories/6/archival_objects/468950" => ["www.muslimphilosophy.com"],
  "/repositories/6/archival_objects/473300" => ["www.muslimphilosophy.com/ei/aristu.htm"],
  "/repositories/3/resources/1813" => ["www.anb.org"],
  "/repositories/5/resources/3499" => ["www.anb.org"]
}.freeze
LINKS = ENV["RECORD"] && ENV["TEXT"] ? { ENV["RECORD"] => [ENV["TEXT"]] }.freeze : DEFAULT_LINKS

def bare(text)
  %r{(?<![\w/.'">=])#{Regexp.escape(text)}(?![\w/.-])}
end

def link_text(node, text)
  case node
  when Hash
    total = 0
    node.each_key do |key|
      node[key], count = link_text(node[key], text)
      total += count
    end
    [node, total]
  when Array
    total = 0
    node.map! do |value|
      value, count = link_text(value, text)
      total += count
      value
    end
    [node, total]
  when String
    [node.gsub(bare(text)) { "<extref href='#{ENV['HREF'] || "https://#{text}"}'>#{text}</extref>" }, node.scan(bare(text)).size]
  else
    [node, 0]
  end
end

puts "#{Time.now} #{write ? 'WRITE' : 'DRY RUN'} against #{@config.base_uri} as #{@config.username}"

CSV.open(log, "w", write_headers: true, headers: %w[record_uri old_url new_url replacements status]) do |csv|
  LINKS.each do |uri, texts|
    record = @client.get(uri).parsed
    changed = 0
    texts.each do |text|
      record["notes"], count = link_text(record["notes"], text)
      changed += count
      status = write ? "replaced" : "dry run"
      status = "not found in record" if count.zero?
      csv << [uri, text, ENV["HREF"] || "https://#{text}", count, status]
    end
    next unless write && changed.positive?

    response = @client.post(uri, record)
    notes = @client.get(uri).parsed["notes"]
    ok = response.status_code == 200 && texts.all? { |text| link_text(Marshal.load(Marshal.dump(notes)), text)[1].zero? }
    csv << [uri, "", "", changed, ok ? "posted and verified" : "FAILED #{response.status_code}: #{response.body.to_s[0, 200]}"]
    csv.flush
  end
end

puts "#{Time.now} done, see #{log}"
