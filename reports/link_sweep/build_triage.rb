require 'csv'
require 'uri'

links_file = "links.csv"
out = "link_triage.csv"
status_files = %w[link_status_non_figgy.csv link_status_recheck.csv link_status_new.csv]
fix_logs = Dir["../../data_fixes/{link_sweep,LAE}/production_write_log*.csv"]
deleted = Dir["../../data_fixes/link_sweep/deleted_*/*.json"].map { |file| "/#{File.basename(file, '.json').sub(/_(\d+)\z/, '/\1').sub(/\A(repositories)_(\d+)_/, '\1/\2/')}" }
unpublished = {}
if File.exist?("unpublished_targets.csv")
  CSV.foreach("unpublished_targets.csv", headers: true, encoding: "UTF-8") { |row| unpublished[[row["record_uri"], row["url"]]] = true if row["target_published"] == "false" }
end
SKIP_HOSTS = %r{\Ahttps?://figgy\.princeton\.edu}i

status = {}
fixed = {}
fix_logs.each do |file|
  CSV.foreach(file, headers: true, encoding: "UTF-8") { |row| fixed[[row["record_uri"], row["old_url"]]] = true if row["status"] == "replaced" }
end
status_files.each do |file|
  CSV.foreach(file, headers: true, encoding: "UTF-8") { |row| status[row["url"]] = row }
end

def homepage?(url)
  path = URI.parse(url).path.to_s
  path.empty? || path == "/"
rescue URI::InvalidURIError
  false
end

def web_category(result)
  code = result["status"]
  case code
  when "dns_error" then "dead_host"
  when "timeout" then "timeout"
  when "ssl_error" then "ssl_error"
  when "invalid_url" then "invalid_url"
  when "error" then "error"
  when "404", "410" then "not_found"
  when "401", "403", "429" then "blocked_check_manually"
  when /\A5/ then "server_error"
  when /\A3/ then "redirect_unresolved"
  when /\A2/
    "redirect_to_homepage" if result["redirects"].to_i.positive? && homepage?(result["final_url"]) && !homepage?(result["url"])
  else "other_#{code}"
  end
end

def local_category(url, kind)
  return "internal_file_path" if kind == "other_scheme" && url.match?(/\A(file:|[a-z]:)/i)
  return "internal_file_path" if url.start_with?("\\\\") || url.match?(/\A[a-z] drive/i)
  return "missing_scheme" if kind == "relative_no_scheme" || url.match?(%r{\A[\w-]+(\.[\w-]+)+(/|\z)})
  return "text_not_url" if url.include?(" ")
  return "other_scheme" if kind == "other_scheme"

  "relative"
end

manual = {}
if File.exist?("manual_categories.csv")
  CSV.foreach("manual_categories.csv", headers: true, encoding: "UTF-8") { |row| manual[row["url"]] = row }
end

context = {}
if File.exist?("record_context.csv")
  CSV.foreach("record_context.csv", headers: true, encoding: "UTF-8") { |row| context[row["record_uri"]] = row }
end

counts = Hash.new(0)
CSV.open(out, "w", write_headers: true,
         headers: %w[category url status final_url record_uri linked_object_uri collection_uri ead_id record_type repo_id field error]) do |csv|
  CSV.foreach(links_file, headers: true, encoding: "UTF-8") do |link|
    url = link["url"]
    next if %w[mailto anchor].include?(link["kind"]) || url.match?(SKIP_HOSTS)
    next if fixed[[link["record_uri"], url]] || deleted.include?(link["record_uri"]) || unpublished[[link["record_uri"], url]]

    result = status[url]
    category = link["kind"] == "absolute" ? (result && web_category(result)) : local_category(url, link["kind"])
    category = manual[url]["category"] if manual[url]
    category = "internal_file_path" if category == "text_not_url" && link["field"] == "external_document.location"
    next if category.nil? || category == "internal_file_path"

    counts[category] += 1
    csv << [category, url, result&.dig("status"), result&.dig("final_url"),
            link["record_uri"], *context[link["record_uri"]]&.values_at("linked_object_uri", "collection_uri", "ead_id") || [nil, nil, nil], link["record_type"], link["repo_id"], link["field"], manual[url]&.dig("note") || result&.dig("error")]
  end
end

counts.sort_by { -_2 }.each { |category, n| puts "#{category}: #{n}" }
puts "triage rows written to #{out}"
