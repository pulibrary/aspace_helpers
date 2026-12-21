require 'csv'
require 'json'
require 'net/http'
require 'uri'

triage = ARGV[0] || "link_triage.csv"
out = ARGV[1] || "archived_copies.csv"
category = ENV["CATEGORY"] || "blocked_check_manually"
BROWSER = {
  "User-Agent" => "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/129.0 Safari/537.36",
  "Accept" => "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
  "Accept-Language" => "en-US,en;q=0.9"
}.freeze

def get(url, headers = {}, limit = 10)
  uri = URI(url)
  limit.times do
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 20, read_timeout: 30) do |http|
      http.request(Net::HTTP::Get.new(uri.request_uri, headers))
    end
    return [response, uri.to_s] unless response.is_a?(Net::HTTPRedirection)

    uri = URI.join(uri.to_s, response["location"])
  end
  [nil, uri.to_s]
rescue StandardError => e
  [e, url]
end

def title(body)
  body.to_s.force_encoding("UTF-8").scrub[%r{<title[^>]*>\s*(.*?)\s*</title>}mi, 1].to_s.gsub(/\s+/, " ")[0, 120]
end

def latest_capture(url)
  query = URI.encode_www_form(url: url, output: "json", filter: "statuscode:200", fl: "timestamp,original", limit: -1)
  3.times do |attempt|
    response, = get("https://web.archive.org/cdx/search/cdx?#{query}")
    if response.is_a?(Net::HTTPSuccess)
      body = response.body.strip
      return body.empty? ? nil : JSON.parse(body)[1]
    end
    sleep(5 * (attempt + 1))
  end
  nil
end

urls = CSV.read(triage, headers: true, encoding: "UTF-8").select { |row| row["category"] == category }.map { |row| row["url"] }.uniq

CSV.open(out, "w", write_headers: true,
         headers: %w[url live_status live_title archive_timestamp archive_url archive_title]) do |csv|
  urls.each do |url|
    fetch_url = url.gsub("&amp;", "&")
    live, = get(fetch_url, BROWSER)
    live_status = live.respond_to?(:code) ? live.code : live.class.to_s
    capture = latest_capture(fetch_url)
    sleep 1.5
    archive_url = capture && "https://web.archive.org/web/#{capture[0]}/#{url}"
    archive_page, = capture ? get("https://web.archive.org/web/#{capture[0]}id_/#{capture[1]}") : nil
    sleep 1.5
    csv << [url, live_status, live.respond_to?(:body) ? title(live.body) : "", capture&.first, archive_url,
            archive_page.respond_to?(:body) ? title(archive_page.body) : ""]
    puts "#{live_status} | #{capture&.first || 'no capture'} | #{url}"
  end
end

puts "done, see #{out}"
