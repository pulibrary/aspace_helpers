# frozen_string_literal: true

require 'json'
require 'net/http'
require 'uri'
require_relative 'subject_normalizer'

# Resolves labels against the LC Name Authority File over the id.loc.gov label
# endpoint, with a disk-backed cache.
#
# Why the API rather than the bulk download: geographic names live in LCNAF, not
# LCSH --
#
#   New Jersey        /authorities/subjects/label/... => 404
#                     /authorities/names/label/...    => 302 n80046086
#
# but the LCNAF bulk file is 7 GB, and after deduplication we only need on the order
# of a thousand distinct strings. The cache means a rerun costs nothing.
#
# The endpoint answers 302 with an X-URI header on a match and 404 otherwise, so a
# HEAD request is enough; we never fetch a body.
module LcnafLookup
  ENDPOINT = 'https://id.loc.gov/authorities/names/label/'
  SUGGEST_ENDPOINT = 'https://id.loc.gov/authorities/names/suggest2/'
  THROTTLE_SECONDS = 0.25
  MAX_RETRIES = 3

  # Disk-backed so a rerun costs nothing. A stored nil means "we asked and LC has no
  # such name", which is different from "not yet asked" -- see #resolve_all.
  class Cache
    def initialize(path)
      @path = path
      @data = File.exist?(path) ? JSON.parse(File.read(path, encoding: 'utf-8')) : {}
      @dirty = false
    end

    def key?(key) = @data.key?(key)
    def [](key) = @data[key]

    def []=(key, value)
      @data[key] = value
      @dirty = true
    end

    def size = @data.size

    def save!
      return unless @dirty

      File.write(@path, JSON.pretty_generate(@data))
      @dirty = false
    end
  end

  class << self
    # labels: strings to resolve. Returns { match_key => { 'uri' =>, 'label' => } | nil }
    # A cached nil means "we asked and LC has no such name" -- not "not yet asked".
    def resolve_all(labels, cache_path:, progress: nil)
      cache = Cache.new(cache_path)
      pending = labels.reject { |label| cache.key?(SubjectNormalizer.match_key(label)) }
      progress&.call("#{labels.count} labels, #{pending.count} not cached")

      pending.each_with_index do |label, i|
        key = SubjectNormalizer.match_key(label)
        cache[key] = begin
          lookup(label)
        rescue StandardError => e
          # One malformed label must not abandon the whole run; record it as a miss
          # and carry on, matching how the data-fix scripts log and continue.
          warn "  LCNAF lookup error for #{label.inspect}: #{e.class}: #{e.message}"
          nil
        end
        if ((i + 1) % 100).zero?
          cache.save!
          progress&.call("  resolved #{i + 1}/#{pending.count}")
        end
        sleep(THROTTLE_SECONDS)
      end
      cache.save!

      labels.each_with_object({}) do |label, out|
        key = SubjectNormalizer.match_key(label)
        out[key] = cache[key]
      end
    end

    # Is this bare string plausibly a place?
    #
    # Used to corroborate the indirect-geographic inference: LCSH writes place
    # subdivision indirectly ("New Jersey--Princeton"), and the local place has no
    # authority record under its bare name -- LCNAF holds "Princeton (N.J.)". So the
    # bare form can never be confirmed by an exact lookup.
    #
    # suggest2 with rdftype=Geographic answers it: a left-anchored search returns only
    # place records, and we accept the segment if any of them is the bare name or a
    # qualified form of it. Measured on the real data this separates cleanly --
    # Princeton 17, Philadelphia 4, Bryn Mawr 2, while "Election", "Board of
    # Education" and the typo "Adminisitration" all return 0.
    def confirm_geographic_all(labels, cache_path:, progress: nil)
      cache = Cache.new(cache_path)
      pending = labels.reject { |l| cache.key?(SubjectNormalizer.match_key(l)) }
      progress&.call("#{labels.count} labels, #{pending.count} not cached")

      pending.each_with_index do |label, i|
        cache[SubjectNormalizer.match_key(label)] = geographic?(label)
        if ((i + 1) % 100).zero?
          cache.save!
          progress&.call("  checked #{i + 1}/#{pending.count}")
        end
        sleep(THROTTLE_SECONDS)
      end
      cache.save!

      labels.each_with_object({}) do |label, out|
        key = SubjectNormalizer.match_key(label)
        out[key] = cache[key]
      end
    end

    def geographic?(label)
      bare = label.to_s.strip.sub(/\.\z/, '')
      return false if bare.empty?

      url = "#{SUGGEST_ENDPOINT}?q=#{encode_path_segment(bare)}&rdftype=Geographic&count=20&searchtype=leftanchored"
      body = get_body(url)
      return false unless body

      parsed = JSON.parse(body)
      pattern = /\A#{Regexp.escape(bare)}(\s*\(.*\))?\z/i
      Array(parsed['hits']).any? { |hit| pattern.match?(hit['aLabel'].to_s) }
    rescue StandardError => e
      warn "  geographic check failed for #{label.inspect}: #{e.class}: #{e.message}"
      false
    end

    def lookup(label)
      candidate_forms(label).each do |form|
        found = lookup_exact(form)
        return found if found
      end
      nil
    end

    # The endpoint is case-SENSITIVE and period-sensitive, despite the documentation
    # describing label search as case-insensitive. Measured against LCNAF:
    #
    #   United States  302     UNITED STATES  404
    #   China          302     China.         404
    #
    # Both failing forms are everywhere in our data -- the AT import left 2,036 uses
    # of "UNITED STATES" and a trailing period on 61.9% of terms -- so a single
    # verbatim lookup would miss most of the geographic names we care about.
    def candidate_forms(label)
      forms = SubjectNormalizer.candidates(label)
      forms += forms.map { |form| titlecase(form) } if shouted?(label)
      forms.uniq
    end

    private

    def shouted?(label)
      text = label.to_s
      text.match?(/[[:upper:]]/) && !text.match?(/[[:lower:]]/)
    end

    def titlecase(text)
      text.downcase.gsub(/\b\w/, &:upcase)
    end

    def lookup_exact(label)
      uri = URI.parse(ENDPOINT + encode_path_segment(label))
      response = head_with_retries(uri)
      return nil unless response&.code == '302'

      target = response['x-uri'] || response['location']
      return nil unless target

      tag, name_title = fetch_record_facts(target)
      { 'uri' => target,
        'label' => decode_pref_label(response['x-preflabel']) || label,
        'marc_tag' => tag,
        'name_title' => name_title }
    end

    # LCNAF is not only places. Asking the label endpoint for "Atwood, Margaret, 1939-"
    # returns a perfectly good name record, and assuming every hit is geographic typed
    # a novelist as a place. The record's own 1XX marcKey says what it is:
    #   151 geographic  100 personal  110 corporate  111 conference  130 uniform title
    # Costs one extra request per hit, cached to disk like everything else here.
    # Returns [marc_tag, name_title?]. A NameTitle record names a WORK -- "India.
    # Constitution", "United States. Declaration of Independence" -- not an agent, even
    # though the heading is built on a corporate body.
    def fetch_record_facts(uri)
      body = get_body("#{uri.sub('http://', 'https://')}.madsrdf.json")
      return [nil, false] unless body

      # tag, then exactly two indicator characters (blank or digit), then a subfield
      tag = body.scan(/"(1[0-9]{2}).{2}\$/).flatten.first
      [tag, body.include?('mads/rdf/v1#NameTitle"')]
    end

    # Percent-encode everything outside the RFC 3986 unreserved set. Headings such
    # as "Olympic Games (10th : 1932 : Los Angeles, Calif.)" contain parentheses and
    # colons that URI.join will not accept in a path.
    def encode_path_segment(label)
      label.to_s.b.gsub(/[^A-Za-z0-9\-._~]/) { |char| format('%%%02X', char.ord) }
    end

    def get_body(url)
      uri = URI.parse(url)
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: 20) do |http|
        http.get(uri.request_uri)
      end
      response.code == '200' ? response.body : nil
    rescue StandardError => e
      warn "  LCNAF type lookup failed for #{url}: #{e.class}: #{e.message}"
      nil
    end

    def head_with_retries(uri)
      retries = 0
      begin
        Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: 15) do |http|
          http.head(uri.request_uri)
        end
      rescue StandardError => e
        retries += 1
        # Same retry ladder as reports/aspace2alma/get_MARCxml.rb.
        if retries <= MAX_RETRIES
          sleep(retries)
          retry
        end
        warn "  LCNAF lookup failed for #{uri}: #{e.class}: #{e.message}"
        nil
      end
    end

    def decode_pref_label(value)
      return nil if value.nil? || value.empty?

      URI::DEFAULT_PARSER.unescape(value).force_encoding(Encoding::UTF_8)
    rescue StandardError
      nil
    end
  end
end
