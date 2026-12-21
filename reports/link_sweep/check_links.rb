require 'csv'
require 'net/http'
require 'uri'

input = ARGV[0] || "links.csv"
out = ARGV[1] || "link_status.csv"
THREADS = (ENV["THREADS"] || 8).to_i
HOST_DELAY = (ENV["HOST_DELAY"] || 0.25).to_f
TIMEOUT = 15
MAX_REDIRECTS = 10
USER_AGENT = "Princeton University Library ArchivesSpace link check".freeze

@host_last = Hash.new(0.0)
@host_lock = Mutex.new

def throttle(host)
  wait = @host_lock.synchronize do
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    slot = [now, @host_last[host] + HOST_DELAY].max
    @host_last[host] = slot
    slot - now
  end
  sleep(wait) if wait.positive?
end

def request(uri, method)
  throttle(uri.host)
  Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                  open_timeout: TIMEOUT, read_timeout: TIMEOUT) do |http|
    klass = method == :head ? Net::HTTP::Head : Net::HTTP::Get
    req = klass.new(uri.request_uri, "User-Agent" => USER_AGENT)
    http.request(req)
  end
end

def check(url)
  uri = URI.parse(url)
  redirects = 0
  method = :head
  loop do
    response = request(uri, method)
    code = response.code.to_i
    if [405, 403, 501].include?(code) && method == :head
      method = :get
      next
    end
    if response.is_a?(Net::HTTPRedirection) && response["location"] && redirects < MAX_REDIRECTS
      redirects += 1
      uri = URI.join(uri.to_s, response["location"])
      next
    end
    return [code.to_s, uri.to_s, redirects, ""]
  end
rescue URI::InvalidURIError => e
  ["invalid_url", url, 0, e.message]
rescue SocketError => e
  ["dns_error", url, 0, e.message]
rescue Net::OpenTimeout, Net::ReadTimeout => e
  ["timeout", url, 0, e.class.to_s]
rescue OpenSSL::SSL::SSLError => e
  ["ssl_error", url, 0, e.message]
rescue StandardError => e
  ["error", url, 0, "#{e.class}: #{e.message}"]
end

urls = []
CSV.foreach(input, headers: true, encoding: "UTF-8") do |row|
  urls << row["url"] if row["kind"] == "absolute"
end
urls.uniq!
puts "#{Time.now} checking #{urls.size} unique URLs with #{THREADS} threads"

queue = Queue.new
urls.each { |url| queue << url }
results = Queue.new

workers = Array.new(THREADS) do
  Thread.new do
    while (url = begin
      queue.pop(true)
    rescue StandardError
      nil
    end)
      results << [url, *check(url)]
    end
  end
end

done = 0
CSV.open(out, "w", write_headers: true,
         headers: %w[url status final_url redirects error]) do |csv|
  until done == urls.size
    csv << results.pop
    done += 1
    puts "#{Time.now} #{done}/#{urls.size}" if (done % 500).zero?
    csv.flush
  end
end
workers.each(&:join)

puts "#{Time.now} done, results in #{out}"
