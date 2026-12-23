# frozen_string_literal: true

require 'json'

module Matching
  CATALOG = 'https://catalog.princeton.edu'
  FIGGY = 'https://figgy.princeton.edu'
  MATCH = 0.92
  POSSIBLE = 0.82
  REPORT_TITLE_FLOOR = 0.5
  SURE = 0.97
  TITLE_SEARCH_SKIP = %w[ST1].freeze
  UUID = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/
  MONTHS = 'january|february|march|april|may|june|july|august|september|october|november|december'
  TRAILING_DATE = /[,;.\s]*(?:(?:#{MONTHS})\s*(?:\d{1,2}\s*,?\s*)?)?\d{4}\s*\z/
  TRAILING_MONTH_DATE = /[,;.\s]*(?:#{MONTHS})\s*(?:\d{1,2}\s*,?\s*)?\d{4}\s*\z/
  REPORT_PREFIX = /\A(?:item\s+)?(?:(?:technical|research|metallurgy|computer sciences|tech)\s+)?(?:report|memo)?\s*(?:no\.?|number|#)?\s*/i
  LC_CALL = /\A[A-Z]{1,3}\s?\d+(?:\.\d+)?\s*\.?\s*[A-Z]\d/
  SUBTITLE_SPLIT = %r{\s:\s|\s/\s}

  class SequenceMatcher
    def initialize(first, second)
      @a = first.chars
      @b = second.chars
      chain_b
    end

    def ratio
      total = @a.length + @b.length
      return 1.0 if total.zero?

      2.0 * matching_blocks.sum { |_, _, size| size } / total
    end

    private

    def chain_b
      @b2j = Hash.new { |h, k| h[k] = [] }
      @b.each_with_index { |elt, i| @b2j[elt] << i }
      n = @b.length
      return unless n >= 200

      ntest = (n / 100) + 1
      @b2j.delete_if { |_, idxs| idxs.length > ntest }
    end

    def matching_blocks
      queue = [[0, @a.length, 0, @b.length]]
      blocks = []
      until queue.empty?
        alo, ahi, blo, bhi = queue.pop
        i, j, k = longest_match(alo, ahi, blo, bhi)
        next if k.zero?

        blocks << [i, j, k]
        queue << [alo, i, blo, j] if alo < i && blo < j
        queue << [i + k, ahi, j + k, bhi] if i + k < ahi && j + k < bhi
      end
      blocks
    end

    def longest_match(alo, ahi, blo, bhi)
      besti = alo
      bestj = blo
      bestsize = 0
      j2len = {}
      (alo...ahi).each do |i|
        newj2len = {}
        (@b2j.key?(@a[i]) ? @b2j[@a[i]] : []).each do |j|
          next if j < blo
          break if j >= bhi

          k = newj2len[j] = j2len.fetch(j - 1, 0) + 1
          next unless k > bestsize

          besti = i - k + 1
          bestj = j - k + 1
          bestsize = k
        end
        j2len = newj2len
      end
      while besti > alo && bestj > blo && @a[besti - 1] == @b[bestj - 1]
        besti -= 1
        bestj -= 1
        bestsize += 1
      end
      bestsize += 1 while besti + bestsize < ahi && bestj + bestsize < bhi && @a[besti + bestsize] == @b[bestj + bestsize]
      [besti, bestj, bestsize]
    end
  end

  module_function

  def py_falsy?(value)
    value.nil? || value == false || (value.is_a?(Numeric) && value.zero?) || (value.respond_to?(:empty?) && value.empty?)
  end

  def round2(value)
    ((value.to_r * 100).round(half: :even) / 100r).to_f
  end

  def fold(text)
    (text || '').unicode_normalize(:nfkd).gsub(/\p{Mn}/, '').downcase
  end

  def strip_as_title(title)
    t = fold(title).sub(/\(revised[^)]*\)\s*\z/, '')
    3.times do
      t = t.sub(TRAILING_DATE, '').strip
      t = t.sub(TRAILING_MONTH_DATE, '').strip
    end
    t
  end

  def norm(text)
    t = fold(text).gsub('[electronic resource]', ' ').partition(' / ').first
    t.gsub(/[^a-z0-9]+/, ' ').split.join(' ')
  end

  def main_title(other)
    fold(other).gsub('[electronic resource]', '').partition(SUBTITLE_SPLIT).first
  end

  def similarity(as_title, other)
    a = norm(strip_as_title(as_title))
    b_full = norm(other)
    b_main = norm(main_title(other))
    return 0.0 if a.empty? || b_full.empty?

    round2([SequenceMatcher.new(a, b_full).ratio, SequenceMatcher.new(a, b_main).ratio].max)
  end

  def word_conflicts(as_title, other)
    a_all = norm(strip_as_title(as_title)).split
    b_all = norm(main_title(other)).split
    content = ->(words) { words.select { |w| w.length >= 5 && !w.match?(/\A\d+\z/) } }
    orphan = ->(w, pool) { pool.none? { |x| SequenceMatcher.new(w, x).ratio >= 0.8 } }
    content.call(a_all).select { |w| orphan.call(w, b_all) } + content.call(b_all).select { |w| orphan.call(w, a_all) }
  end

  def tokens(text)
    fold(text).scan(/[a-z]+|\d+/).map { |x| x.match?(/\A\d+\z/) ? x.to_i : x }
  end

  def report_no(container, component_id)
    if container && !container.match?(/\A(box|folder)\b/i)
      rn = container.sub(REPORT_PREFIX, '').gsub(/\bno\.\s*/i, '').strip
      return rn unless rn.empty?
    end
    py_falsy?(component_id) ? nil : component_id
  end

  def report_match(report_number, strings)
    key = tokens(report_number)
    return nil if key.empty?

    strings.each do |s|
      next if (s || '').strip.match?(LC_CALL)

      tk = tokens(s)
      return s if (0..(tk.length - key.length)).any? { |i| tk[i, key.length] == key }
    end
    nil
  end

  def year_of(dates)
    dates.each do |d|
      m = (d || '').match(/\b(1[89]\d\d|20\d\d)\b/)
      return m[1].to_i if m
    end
    nil
  end

  def manifest_for(fid, ftype)
    path = "#{(ftype || 'Scanned Resource').strip.downcase.gsub(/\s+/, '_')}s"
    "#{FIGGY}/concern/#{path}/#{fid}/manifest"
  end

  def figgy_doc(doc)
    attrs = doc['attributes'] || {}
    val = lambda do |k|
      v = attrs[k]
      v.is_a?(Hash) ? (v['attributes'] || {})['value'] : v
    end
    first = lambda do |k|
      v = val.call(k)
      v.is_a?(Array) && !v.empty? ? v[0] : v
    end
    title = py_falsy?(val.call('figgy_title_ssi')) ? first.call('title') : val.call('figgy_title_ssi')
    title = title[0] if title.is_a?(Array)
    calls = py_falsy?(val.call('call_number_tsim')) ? [] : val.call('call_number_tsim')
    srcs = py_falsy?(val.call('source_metadata_identifier_ssim')) ? [] : val.call('source_metadata_identifier_ssim')
    {
      'id' => doc['id'], 'type' => doc['type'], 'title' => title,
      'call_numbers' => calls.is_a?(Array) ? calls : [calls],
      'source_ids' => srcs.is_a?(Array) ? srcs : [srcs],
      'ark' => first.call('identifier_ssim'), 'state' => first.call('state_ssim')
    }
  end

  def query_text(title)
    words = strip_as_title(title).gsub(%r{[:"()\[\]{}^~*?\\/!+&|,;.]+}, ' ').split.map { |w| w.gsub(/\A[-']+|[-']+\z/, '') }
    words.reject(&:empty?).first(12).join(' ')
  end

  def query_fallback(title)
    norm(strip_as_title(title)).split.first(12).join(' ')
  end

  def list_of(raw, key)
    v = raw[key]
    return [] if py_falsy?(v)

    v.is_a?(Array) ? v : [v]
  end

  def parse_json_field(value)
    value.is_a?(String) ? JSON.parse(value) : value
  rescue JSON::ParserError
    nil
  end

  def bib_figgy(raw)
    entries = parse_json_field(py_falsy?(raw['figgy_1display']) ? [] : raw['figgy_1display'])
    Array(entries).filter_map do |f|
      next unless f.is_a?(Hash) && !py_falsy?(f['iiif_manifest_url'])

      { 'manifest' => f['iiif_manifest_url'], 'ark' => f['ark'] }
    end
  end

  def bib_links(raw, figgy)
    ea = raw['electronic_access_1display']
    return [] if py_falsy?(ea)

    ea = parse_json_field(ea)
    urls = ea.is_a?(Hash) ? ea.keys : Array(ea)
    arks = figgy.reject { |f| py_falsy?(f['ark']) }.map { |f| f['ark'].split('ark:', -1).last || '' }.uniq
    urls.select { |u| u.is_a?(String) && u.start_with?('http') }
        .reject { |u| arks.any? { |a| !a.empty? && u.include?(a) } || u.include?('figgy.princeton.edu') }
  end

  def bib_info(raw)
    figgy = bib_figgy(raw)
    thesis = raw.select { |k, _| k.include?('dissert') }.values
                .flat_map { |v| v.is_a?(Array) ? v : [v] }.reject { |n| py_falsy?(n) }.map(&:to_s)
    thesis += list_of(raw, 'format').select { |f| f.downcase.include?('thesis') }
    {
      'thesis' => thesis.join('; '),
      'title' => list_of(raw, 'title_display').first || '',
      'pub' => list_of(raw, 'pub_created_display').join('; '),
      'year' => raw['pub_date_start_sort'],
      'format' => list_of(raw, 'format').join('; '),
      'series' => list_of(raw, 'series_display').join('; '),
      'report_strings' => list_of(raw, 'tech_report_no_display') + list_of(raw, 'call_number_display') + list_of(raw, 'series_display'),
      'call' => list_of(raw, 'call_number_display').join('; '),
      'figgy' => figgy, 'links' => bib_links(raw, figgy)
    }
  end

  def title_conflicts(comp, info, score)
    return [] if score >= SURE

    conflicts = word_conflicts(comp['title'], info['title'])
    conflicts = ['short title'] if conflicts.empty? && norm(strip_as_title(comp['title'])).split.length < 5
    conflicts
  end

  def classify(comp, score, report_hit, info)
    distinctive = !py_falsy?(comp['report_no']) && fold(comp['report_no']).scan(/[a-z]/).length >= 2
    pub = fold(info['pub'])
    princeton = pub.include?('princeton') && !pub.include?('university press')
    near = !py_falsy?(comp['year']) && !py_falsy?(info['year']) && (Integer(info['year']) - comp['year']).abs <= 2
    s = format('%.2f', score)
    if report_hit && (score >= POSSIBLE || (distinctive && score >= REPORT_TITLE_FLOOR))
      return ['match', "report no. #{report_hit}; title (#{s})"]
    end

    if score >= MATCH && (princeton || near)
      conflicts = title_conflicts(comp, info, score)
      return ['match', "title (#{s})"] if conflicts.empty?

      return ['possible', "title (#{s}) – review: #{conflicts.join('/')}"]
    end
    return ['possible', "report no. #{report_hit}; title (#{s}) – review"] if report_hit && score >= REPORT_TITLE_FLOOR
    return ['possible', "title (#{s}) – review"] if score >= POSSIBLE && (princeton || near || py_falsy?(comp['year']))

    [nil, nil]
  end
end
