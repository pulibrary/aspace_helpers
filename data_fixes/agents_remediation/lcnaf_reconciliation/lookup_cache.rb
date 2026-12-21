# frozen_string_literal: true

require 'json'
require 'net/http'
require 'uri'

module Http
  RETRYABLE = /\A5\d\d\z/
  MAX_RETRIES = 3
  MAX_RATE_LIMIT_RETRIES = 6

  module_function

  def get(url, accept: nil, follow: 4)
    res = request(Net::HTTP::Get, url, accept)
    if res.is_a?(Net::HTTPRedirection) && follow.positive?
      return get(URI.join(url, res['location']).to_s, accept: accept, follow: follow - 1)
    end

    res.body&.force_encoding(Encoding::UTF_8)
    res
  end

  def head(url)
    request(Net::HTTP::Head, url, nil)
  end

  def request(klass, url, accept)
    uri = URI.parse(url)
    attempts = 0
    limited = 0
    loop do
      res = begin
        Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 15, read_timeout: 30) do |http|
          req = klass.new(uri.request_uri)
          req['Accept'] = accept if accept
          req['User-Agent'] = 'PUL aspace_helpers agent reconciliation'
          http.request(req)
        end
      rescue StandardError
        attempts += 1
        raise if attempts > MAX_RETRIES

        sleep(attempts * 2)
        next
      end

      if res.code == '429'
        limited += 1
        raise "HTTP 429 after #{MAX_RATE_LIMIT_RETRIES} waits" if limited > MAX_RATE_LIMIT_RETRIES

        wait = [res['retry-after'].to_i, 30 * limited].max
        warn "  rate limited by #{uri.host}; waiting #{wait}s"
        sleep(wait)
        next
      end
      if RETRYABLE.match?(res.code)
        attempts += 1
        raise "HTTP #{res.code}" if attempts > MAX_RETRIES

        sleep(attempts * 2)
        next
      end
      return res
    end
  end

  def encode_path_segment(text)
    text.to_s.b.gsub(/[^A-Za-z0-9\-._~]/) { |char| format('%%%02X', char.ord) }
  end
end

module LookupCache
  class Store
    SAVE_EVERY = 200

    def initialize(path)
      @path = path
      @data = File.exist?(path) ? JSON.parse(File.read(path, encoding: 'utf-8')) : {}
      @lock = Mutex.new
      @writes = 0
    end

    def key?(key) = @lock.synchronize { @data.key?(key) }
    def [](key) = @lock.synchronize { @data[key] }
    def size = @lock.synchronize { @data.size }
    def values = @lock.synchronize { @data.values }

    def []=(key, value)
      due = @lock.synchronize do
        @data[key] = value
        @writes += 1
        (@writes % SAVE_EVERY).zero?
      end
      save! if due
    end

    def save!
      @lock.synchronize do
        tmp = "#{@path}.tmp"
        File.write(tmp, JSON.generate(@data))
        File.rename(tmp, @path)
      end
    end
  end

  module_function

  def fill(keys, store, label:, threads: 4, throttle: 0.25)
    pending = keys.compact.uniq.reject { |key| store.key?(key) }
    puts "#{label}: #{keys.compact.uniq.size} keys, #{pending.size} not cached"
    return if pending.empty?

    queue = Queue.new
    pending.each { |key| queue << key }
    done = 0
    failed = 0
    count_lock = Mutex.new
    workers = Array.new(threads) do
      Thread.new do
        while (key = next_key(queue))
          begin
            store[key] = yield(key)
          rescue StandardError => e
            count_lock.synchronize { failed += 1 }
            warn "  #{label} #{key.inspect}: #{e.class}: #{e.message}"
          end
          n = count_lock.synchronize { done += 1 }
          puts "  #{label}: #{n}/#{pending.size} #{Time.now.strftime('%H:%M')}" if (n % 500).zero?
          sleep(throttle)
        end
      end
    end
    workers.each(&:join)
    store.save!
    puts "  #{label}: done, #{failed} failed (not cached, retried on the next run)"
  end

  def fill_batches(keys, store, label:, batch_size:, throttle: 1.0)
    pending = keys.compact.uniq.reject { |key| store.key?(key) }
    puts "#{label}: #{keys.compact.uniq.size} keys, #{pending.size} not cached"
    pending.each_slice(batch_size).with_index(1) do |batch, i|
      yield(batch).each { |key, value| store[key] = value }
      puts "  #{label}: #{[i * batch_size, pending.size].min}/#{pending.size}" if (i % 10).zero?
    rescue StandardError => e
      warn "  #{label} batch #{i}: #{e.class}: #{e.message} (not cached, retried on the next run)"
    ensure
      sleep(throttle)
    end
    store.save!
  end

  def next_key(queue)
    queue.pop(true)
  rescue ThreadError
    nil
  end
end
