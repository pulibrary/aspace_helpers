# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'net/http'
require 'uri'

class Fetcher
  USER_AGENT = 'aspace-helpers-reconciliation (Princeton University Library)'
  RETRY_STATUSES = [429, 500, 502, 503, 504].freeze
  NETWORK_ERRORS = [IOError, SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError, Net::HTTPBadResponse].freeze

  attr_reader :count, :failures

  def self.query(params)
    params.map { |k, v| "#{encode(k)}=#{encode(v)}" }.join('&')
  end

  def self.encode(value)
    value.to_s.b.gsub(/[^a-zA-Z0-9_.~ -]/n) { |c| format('%%%02X', c.ord) }.tr(' ', '+')
  end

  def initialize(cache_dir, interval: 1.0)
    @cache_dir = cache_dir
    @interval = interval
    @last = {}
    @locks = {}
    @guard = Mutex.new
    @count = 0
    @failures = []
    FileUtils.mkdir_p(cache_dir)
  end

  def get(url, kind: 'json')
    path = File.join(@cache_dir, "#{Digest::SHA256.hexdigest(kind + url)}.json")
    return JSON.parse(File.read(path, encoding: 'UTF-8')) if File.exist?(path)

    result = fetch_with_retries(url, kind)
    failed = result.delete('retry')
    @guard.synchronize do
      @count += 1
      if failed
        @failures << [url, result['status'] || result['error']]
        return result
      end
    end
    File.write(path, JSON.generate(result))
    result
  end

  private

  def fetch_with_retries(url, kind)
    host = URI(url).host
    result = nil
    4.times do |attempt|
      result = throttled(host) { request(url, kind) }
      break unless result['retry']

      sleep(10 * (attempt + 1))
    end
    result
  end

  def throttled(host)
    lock = @guard.synchronize { @locks[host] ||= Mutex.new }
    lock.synchronize do
      gap = Time.now.to_f - @last.fetch(host, 0)
      sleep(@interval - gap) if gap < @interval
      begin
        yield
      ensure
        @last[host] = Time.now.to_f
      end
    end
  end

  def request(url, kind)
    response, final = follow(URI(url))
    status = response.code.to_i
    if status >= 400
      return { 'status' => status, 'retry' => true } if RETRY_STATUSES.include?(status) && kind == 'json'

      return { 'status' => status, 'final' => final }
    end
    return { 'status' => status, 'final' => final } if kind == 'status'

    { 'status' => status, 'data' => JSON.parse(response.body.force_encoding('UTF-8')) }
  rescue *NETWORK_ERRORS, JSON::ParserError => e
    return { 'status' => nil, 'error' => e.class.name } if kind == 'status'

    { 'status' => nil, 'error' => e.message, 'retry' => true }
  end

  def follow(uri, limit = 10)
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 30, read_timeout: 30) do |http|
      http.get(uri.request_uri, 'User-Agent' => USER_AGENT)
    end
    return [response, uri.to_s] unless response.is_a?(Net::HTTPRedirection) && limit.positive?

    follow(URI.join(uri.to_s, response['location']), limit - 1)
  end
end
