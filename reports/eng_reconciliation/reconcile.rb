# frozen_string_literal: true

require 'json'
require 'optparse'
require 'tmpdir'
require_relative 'fetcher'
require_relative 'matching'

class Reconciler
  include Matching

  def initialize(aspace_json, cache_dir, only: nil)
    @data = JSON.parse(File.read(aspace_json, encoding: 'UTF-8'))
    @fetcher = Fetcher.new(cache_dir)
    @comps = build_components(only)
  end

  def run(out_json)
    log("components: #{@comps.length}")
    cat_results = {}
    fig_results = {}
    by_source = {}
    eads = @comps.map { |c| c['ead_id'] }.uniq.sort
    [Thread.new { catalog_worker(cat_results) }, Thread.new { figgy_worker(eads, fig_results, by_source) }].each(&:join)

    pool_within_collection(cat_results, fig_results)
    write(out_json, cat_results, fig_results, by_source, figgy_by_bib(cat_results), link_status(cat_results))
    log("done; #{@fetcher.count} network requests, #{@fetcher.failures.length} failed")
    @fetcher.failures.each { |url, why| log("FAILED #{why} #{url}") }
  end

  private

  def log(message)
    puts "#{Time.now.strftime('%H:%M:%S')} #{message}"
    $stdout.flush
  end

  def build_components(only)
    wanted = only&.split(',')
    @data['resources'].flat_map do |r|
      next [] if wanted && !wanted.include?(r['ead_id'])

      r['components'].map do |c|
        title = c['title'] || ''
        c.merge(
          'ead_id' => r['ead_id'], 'resource_uri' => r['uri'],
          'report_no' => report_no(c['containers'].first, c['component_id']),
          'year' => year_of(c['dates']),
          'skip_title_search' => TITLE_SEARCH_SKIP.include?(r['ead_id']) || c['level'] == 'series',
          'query' => ['undated', ''].include?(title.downcase) ? '' : query_text(title)
        )
      end
    end
  end

  def figgy_search(query, per_page: 20)
    result = @fetcher.get("#{FIGGY}/catalog.json?#{Fetcher.query('q' => query, 'per_page' => per_page)}")
    ((result['data'] || {})['data'] || []).map { |d| figgy_doc(d) }
  end

  def catalog_search(title)
    url = "#{CATALOG}/catalog.json?#{Fetcher.query('q' => title, 'search_field' => 'title', 'per_page' => 10)}"
    ((@fetcher.get(url)['data'] || {})['data'] || []).map do |d|
      attrs = d['attributes'] || {}
      t = attrs['title']
      t = (t['attributes'] || {})['value'] if t.is_a?(Hash)
      [d['id'], t || '', holding_calls(attrs['holdings_1display'])]
    end
  end

  def holding_calls(holdings)
    holdings = (holdings['attributes'] || {})['value'] if holdings.is_a?(Hash)
    holdings = parse_json_field(holdings) || {} if holdings.is_a?(String)
    return [] unless holdings.is_a?(Hash)

    holdings.values.filter_map { |v| v['call_number'] if v.is_a?(Hash) && !py_falsy?(v['call_number']) }
  end

  def catalog_raw(bib)
    @fetcher.get("#{CATALOG}/catalog/#{bib}/raw")['data'] || {}
  end

  def search_with_fallback(comp)
    hits = yield(comp['query'])
    fallback = query_fallback(comp['title'])
    hits = yield(fallback) if hits.empty? && fallback != comp['query']
    hits
  end

  def catalog_candidates(comp)
    search_with_fallback(comp) { |q| catalog_search(q) }.filter_map do |bib, title, calls|
      score = similarity(comp['title'], title)
      call_hit = comp['report_no'] && report_match(comp['report_no'], calls)
      next if score < POSSIBLE && !(call_hit && score >= REPORT_TITLE_FLOOR)

      info = bib_info(catalog_raw(bib))
      score = [score, similarity(comp['title'], info['title'])].max
      report_hit = comp['report_no'] && report_match(comp['report_no'], info['report_strings'])
      status, basis = classify(comp, score, report_hit, info)
      { 'bib' => bib, 'status' => status, 'basis' => basis }.merge(info) if status
    end
  end

  def catalog_worker(results)
    @comps.each_with_index do |c, i|
      results[c['ref_id']] = c['skip_title_search'] || c['query'].empty? ? [] : catalog_candidates(c)
      log("catalog #{i + 1}/#{@comps.length}") if ((i + 1) % 50).zero?
    end
  end

  def collect_ref_id_objects(eads, by_source)
    eads.each do |ead|
      page = 1
      loop do
        url = "#{FIGGY}/catalog.json?#{Fetcher.query('q' => "#{ead}*", 'per_page' => 100, 'page' => page)}"
        result = @fetcher.get(url)['data'] || {}
        (result['data'] || []).each do |d|
          doc = figgy_doc(d)
          doc['source_ids'].each { |s| (by_source[s] ||= []) << doc }
        end
        pages = (result['meta'] || {})['pages'] || {}
        break if py_falsy?(result['data']) || py_falsy?(pages['next_page']) || page >= (pages['total_pages'] || 0)

        page += 1
      end
    end
  end

  def figgy_worker(eads, results, by_source)
    collect_ref_id_objects(eads, by_source)
    log("figgy ref_id objects: #{by_source.values.sum(&:length)}")
    @comps.each_with_index do |c, i|
      results[c['ref_id']] = if c['skip_title_search'] || c['query'].empty?
                               []
                             else
                               search_with_fallback(c) { |q| figgy_search(q, per_page: 10) }.filter_map do |doc|
                                 score = similarity(c['title'], doc['title'] || '')
                                 doc.merge('score' => score) if score >= POSSIBLE
                               end
                             end
      log("figgy #{i + 1}/#{@comps.length}") if ((i + 1) % 50).zero?
    end
  end

  def pool_bibs(comp, bibs, cat_results)
    have = cat_results[comp['ref_id']].map { |b| b['bib'] }
    bibs.each do |bib, b|
      next if have.include?(bib)

      score = similarity(comp['title'], b['title'])
      report_hit = comp['report_no'] && report_match(comp['report_no'], b['report_strings'])
      status, basis = classify(comp, score, report_hit, b)
      cat_results[comp['ref_id']] << b.merge('status' => status, 'basis' => "#{basis} [found for sibling]") if status && score >= POSSIBLE
    end
  end

  def pool_figgy(comp, figs, fig_results)
    have = fig_results[comp['ref_id']].map { |f| f['id'] }
    figs.each do |fid, f|
      next if have.include?(fid)

      score = similarity(comp['title'], f['title'] || '')
      fig_results[comp['ref_id']] << f.merge('score' => score) if score >= POSSIBLE
    end
  end

  def collection_pool(group, results, key)
    group.each_with_object({}) do |c, pool|
      results.fetch(c['ref_id'], []).each { |item| pool[item[key]] = item }
    end
  end

  def pool_within_collection(cat_results, fig_results)
    @comps.group_by { |c| c['ead_id'] }.each_value do |group|
      bibs = collection_pool(group, cat_results, 'bib')
      figs = collection_pool(group, fig_results, 'id')
      group.reject { |c| c['query'].empty? }.each do |c|
        pool_bibs(c, bibs, cat_results)
        pool_figgy(c, figs, fig_results)
      end
    end
  end

  def figgy_by_bib(cat_results)
    bibs = cat_results.values.flatten.select { |b| b['status'] == 'match' && !b['figgy'].empty? }.map { |b| b['bib'] }.uniq.sort
    found = bibs.to_h { |bib| [bib, figgy_search(bib)] }
    log("figgy lookups for matched bibs: #{bibs.length}")
    found
  end

  def link_status(cat_results)
    urls = cat_results.values.flatten.flat_map { |b| b['links'] }.uniq.sort
    checked = urls.to_h { |url| [url, @fetcher.get(url, kind: 'status')] }
    log("856 links checked: #{urls.length}")
    checked
  end

  def write(out_json, cat_results, fig_results, by_source, by_bib, links)
    File.write(out_json, JSON.generate(
                           'pulled' => @data['pulled'],
                           'resources' => @data['resources'].map { |r| r.slice('uri', 'ead_id', 'title') },
                           'digital_objects' => @data['digital_objects'], 'components' => @comps,
                           'catalog' => cat_results, 'figgy_title' => fig_results, 'figgy_by_source' => by_source,
                           'figgy_by_bib' => by_bib, 'link_status' => links
                         ))
  end
end

if $PROGRAM_NAME == __FILE__
  options = { cache: File.join(Dir.tmpdir, 'eng_reconciliation_cache') }
  parser = OptionParser.new do |o|
    o.banner = 'Usage: reconcile.rb ASPACE_JSON OUT_JSON [options]'
    o.on('--cache DIR', 'response cache directory') { |v| options[:cache] = v }
    o.on('--only EADS', 'comma-separated EAD ids to limit the run to') { |v| options[:only] = v }
  end
  parser.parse!
  abort(parser.help) unless ARGV.length == 2
  Reconciler.new(ARGV[0], options[:cache], only: options[:only]).run(ARGV[1])
end
