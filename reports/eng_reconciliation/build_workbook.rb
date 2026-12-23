# frozen_string_literal: true

require 'caxlsx'
require 'json'
require 'optparse'
require 'roo'
require_relative 'matching'

class WorkbookBuilder
  include Matching

  STATUS_COLORS = {
    'Agree' => 'FFC6EFCE', 'Different' => 'FFF8CBAD', 'Catalog only' => 'FFFFE699',
    'ArchivesSpace only' => 'FFFFE699', 'None' => 'FFD9D9D9'
  }.freeze
  TOP_WRAP = { wrap_text: true, vertical: :top }.freeze
  FULL_HEADERS = ['Collection', 'Title (ArchivesSpace)', 'Ref ID', 'Component ID', 'Report no.', 'Date',
                  'ArchivesSpace vs. catalog figgy links', 'ArchivesSpace digital object links', 'Bib ID(s)',
                  'Figgy manifests attached to bib(s)', 'Other bib links (856)',
                  'Matching figgy objects linked from neither', 'Possible bibs (review)', 'Flags', 'Finding aid link'].freeze
  FULL_WIDTHS = [10, 48, 16, 12, 18, 16, 18, 60, 20, 72, 60, 60, 20, 50, 45].freeze
  BIB_HEADERS = ['Collection', 'Ref ID', 'Bib ID', 'Match', 'Match basis', 'Bib title', 'Pub. date', 'Format', 'Series',
                 'Call number', 'Figgy manifests attached', 'Other links (856)', 'Catalog link', 'Thesis note'].freeze
  BIB_WIDTHS = [10, 15, 19, 10, 38, 55, 9, 10, 25, 20, 70, 60, 50, 40].freeze
  FIGGY_HEADERS = ['Collection', 'Ref ID', 'Figgy ID', 'Match', 'Match basis', 'Linked from', 'Figgy title', 'Call number',
                   'Source metadata ID', 'ARK', 'State', 'Type', 'Manifest', 'Figgy link'].freeze
  FIGGY_WIDTHS = [10, 15, 38, 10, 45, 22, 50, 18, 20, 24, 10, 16, 72, 62].freeze
  STAKEHOLDER_HEADERS = ['Collection', 'Title (from ASpace)', 'Ref ID', 'component <id>', 'Report no.', 'Date',
                         'ASpace vs. Catalog figgy links', 'Figgy manifests attached to ASpace components', 'mmsid(s)',
                         'Figgy manifests attached to bib(s)', 'Other bib links (856)', 'Possible bibs (review)',
                         'Finding aid link'].freeze
  STAKEHOLDER_WIDTHS = [10, 48, 15, 12, 24, 18, 13, 60, 20, 72, 60, 20, 45].freeze
  CHECKS = [
    ['ArchivesSpace and catalog link DIFFERENT figgy objects', 18, ->(f) { f.include?('DIFFERENT figgy') }],
    ['More than one bib in catalog', 13, ->(f) { f.match?(/\b\d+ bibs\b/) }],
    ['ArchivesSpace links no digital object, but bib does', 13, ->(f) { f.include?('no digital object, but') }],
    ['Title is series heading – needs real title', 13, ->(f) { f.include?('series heading') }],
    ['No digital object found', 13, ->(f) { f.include?('No digital object found') }],
    ['Title missing', 13, ->(f) { f.include?('Title missing') }],
    ['Matched record is a thesis', 13, ->(f) { f.include?('Matched record is a thesis') }],
    ['DataSpace copy (senior thesis)', 13, ->(f) { f.include?('DataSpace') }],
    ['Not searched in catalog', 13, ->(f) { f.include?('Not searched by title') }]
  ].freeze
  KNOWN_FLAG = /Matched record is a thesis|DIFFERENT figgy|^\d+ bibs$|no digital object, but|series heading|No digital object found|Title missing|DataSpace|Not searched by title/
  HIDDEN_LEVELS = %w[series subseries recordgrp].freeze

  def initialize(results_json, replace: [], rejected_path: nil)
    @data = JSON.parse(File.read(results_json, encoding: 'UTF-8'))
    @replace = replace
    @rejected = load_rejected(rejected_path)
    eads = @data['resources'].map { |r| r['ead_id'] }.sort_by { |e| natural(e) }
    @order = eads.each_with_index.to_h
    @recon = []
    @bib_rows = []
    @figgy_rows = []
    @earlier = {}
  end

  def build(out_path, stakeholder: nil)
    components.each { |c| add_component(c) }
    merge_earlier
    write_full(out_path)
    write_stakeholder(stakeholder) if stakeholder
    puts "#{@recon.length} components, #{@bib_rows.length} bib rows, #{@figgy_rows.length} figgy rows -> #{out_path}"
  end

  private

  def natural(ref)
    (ref || '').split(/(\d+)/, -1).map { |x| x.match?(/\A\d+\z/) ? x.to_i : x }
  end

  def stable_sort(rows, &key)
    rows.each_with_index.sort_by { |row, i| [*key.call(row), i] }.map(&:first)
  end

  def load_rejected(path)
    return {} unless path && File.exist?(path)

    lines = File.readlines(path, chomp: true, encoding: 'UTF-8').reject(&:empty?)
    header = lines.shift.split("\t")
    lines.to_h do |line|
      row = header.zip(line.split("\t", -1)).to_h
      [[row['ref_id'], row['bib']], row['reason']]
    end
  end

  def components
    comps = @data['components'].reject { |c| HIDDEN_LEVELS.include?(c['level']) }
    stable_sort(comps) { |c| [@order[c['ead_id']], natural(c['ref_id'])] }
  end

  def figgy_id(url)
    return nil unless (url || '').include?('figgy.princeton.edu')

    url[UUID]
  end

  def dead(status)
    s = status['status']
    return "  [dead link: #{status.fetch('error', 'no response')}]" if s.nil?

    s >= 400 ? "  [dead link: #{s}]" : ''
  end

  def joined(items, separator = "\n")
    items.empty? ? nil : items.join(separator)
  end

  def digital_object_links(comp, flags)
    links = []
    comp['digital_objects'].each do |uri|
      dobj = @data['digital_objects'].fetch(uri, {})
      flags << 'ArchivesSpace digital object unpublished' if dobj['publish'] == false
      versions = dobj['file_versions'] || []
      versions.each do |fv|
        links << fv
        flags << 'ArchivesSpace digital object is not a figgy link' unless figgy_id(fv)
      end
      flags << 'ArchivesSpace digital object has no file version' if versions.empty?
    end
    links
  end

  def mark_rejected(ref, bibs)
    bibs.each do |b|
      reason = @rejected[[ref, b['bib']]]
      next unless reason

      b['status'] = 'rejected'
      b['basis'] = "#{b['basis']}; rejected on review: #{reason}"
    end
  end

  def figgy_candidates(comp, matched, as_links)
    figgy = {}
    add = lambda do |doc, status, basis|
      existing = figgy[doc['id']]
      if existing
        existing.merge!('status' => status, 'basis' => basis) if existing['status'] != 'match' && status == 'match'
      else
        figgy[doc['id']] = doc.merge('status' => status, 'basis' => basis)
      end
    end
    add_ref_id_objects(comp, add)
    add_bib_objects(comp, matched, figgy, add)
    add_title_objects(comp, add)
    as_links.filter_map { |u| figgy_id(u) }.each do |fid|
      next if figgy.key?(fid)

      add.call({ 'id' => fid, 'title' => '(linked from ArchivesSpace; not in figgy public search)', 'call_numbers' => [],
                 'source_ids' => [], 'ark' => nil, 'state' => nil, 'type' => nil,
                 'manifest' => as_links.find { |u| u.include?(fid) } }, 'match', 'ArchivesSpace digital object')
    end
    figgy
  end

  def add_ref_id_objects(comp, add)
    @data['figgy_by_source'].fetch(comp['ref_id'], []).each do |doc|
      add.call(doc, 'match', "figgy source id = ref_id; title (#{format('%.2f', similarity(comp['title'], doc['title'] || ''))})")
    end
  end

  def add_bib_objects(comp, matched, figgy, add)
    matched.each do |b|
      @data['figgy_by_bib'].fetch(b['bib'], []).each do |doc|
        next unless doc['source_ids'].include?(b['bib'])

        score = format('%.2f', similarity(comp['title'], doc['title'] || ''))
        add.call(doc, 'match', "figgy source id = bib #{b['bib']}; title (#{score})")
      end
      b['figgy'].each do |f|
        fid = figgy_id(f['manifest'])
        next unless fid && !figgy.key?(fid)

        add.call({ 'id' => fid, 'title' => "(attached to bib #{b['bib']}; not in figgy public search)",
                   'call_numbers' => [], 'source_ids' => [], 'ark' => (f['ark'] || '').sub('http://arks.princeton.edu/', ''),
                   'state' => nil, 'type' => nil, 'manifest' => f['manifest'] }, 'match', "attached to bib #{b['bib']}")
      end
    end
  end

  def add_title_objects(comp, add)
    @data['figgy_title'].fetch(comp['ref_id'], []).each do |doc|
      s = doc['score']
      conflicts = s < SURE ? word_conflicts(comp['title'], doc['title'] || '') : []
      if s >= MATCH && conflicts.empty?
        add.call(doc, 'match', "title (#{format('%.2f', s)})")
      elsif s >= MATCH
        add.call(doc, 'possible', "title (#{format('%.2f', s)}) – review: #{conflicts.join('/')}")
      elsif s >= POSSIBLE
        add.call(doc, 'possible', "title (#{format('%.2f', s)}) – review")
      end
    end
  end

  def link_figgy(figgy, as_ids, cat_ids)
    figgy.each_value do |f|
      sources = []
      sources << 'ArchivesSpace' if as_ids.include?(f['id'])
      sources << 'catalog' if cat_ids.include?(f['id'])
      f['linked'] = sources.empty? ? 'NOT LINKED' : sources.join('; ')
      f['manifest'] = py_falsy?(f['manifest']) ? manifest_for(f['id'], f['type']) : f['manifest']
    end
  end

  def figgy_status(as_ids, cat_ids)
    as_set = as_ids.uniq.sort
    cat_set = cat_ids.uniq.sort
    return as_set == cat_set ? 'Agree' : 'Different' if !as_set.empty? && !cat_set.empty?
    return 'Catalog only' unless cat_set.empty?
    return 'ArchivesSpace only' unless as_set.empty?

    'None'
  end

  def component_flags(comp, flags, status, context)
    matched, unlinked, as_ids, cat_ids = context.values_at(:matched, :unlinked, :as_ids, :cat_ids)
    flags.unshift('ArchivesSpace and catalog link DIFFERENT figgy objects') if status == 'Different'
    flags.unshift('ArchivesSpace has no digital object, but figgy does') if as_ids.empty? && (!cat_ids.empty? || !unlinked.empty?)
    flags << 'No digital object found' if status == 'None' && unlinked.empty?
    if matched.any? { |b| b['bib'].start_with?('dsp') || b['links'].any? { |u| u.include?('/88435/dsp') } }
      flags << 'DataSpace copy (senior thesis) linked from catalog'
    end
    flags << 'Matched record is a thesis' if matched.any? { |b| !py_falsy?(b['thesis']) }
    flags << "#{matched.length} bibs" if matched.length > 1
    flags << 'Title missing' if ['', 'undated'].include?((comp['title'] || '').strip.downcase)
    flags << 'Component unpublished' if comp['publish'] == false
    flags << 'Not searched by title' if comp['skip_title_search'] && TITLE_SEARCH_SKIP.include?(comp['ead_id'])
    flags.uniq
  end

  def add_component(comp)
    ref = comp['ref_id']
    flags = []
    as_links = digital_object_links(comp, flags)
    as_ids = as_links.filter_map { |u| figgy_id(u) }
    bibs = @data['catalog'].fetch(ref, [])
    mark_rejected(ref, bibs)
    matched = bibs.select { |b| b['status'] == 'match' }
    cat_ids = matched.flat_map { |b| b['figgy'].filter_map { |f| figgy_id(f['manifest']) } }
    figgy = figgy_candidates(comp, matched, as_links)
    link_figgy(figgy, as_ids, cat_ids)
    status = figgy_status(as_ids, cat_ids)
    unlinked = figgy.values.select { |f| f['status'] == 'match' && f['linked'] == 'NOT LINKED' }
    flags = component_flags(comp, flags, status, { matched: matched, unlinked: unlinked, as_ids: as_ids, cat_ids: cat_ids })
    @recon << recon_row(comp, status, as_links, bibs, unlinked, flags)
    bibs.each { |b| @bib_rows << bib_row(comp, b) }
    figgy.each_value { |f| @figgy_rows << figgy_row(comp, f) }
  end

  def recon_row(comp, status, as_links, bibs, unlinked, flags)
    matched = bibs.select { |b| b['status'] == 'match' }
    links = @data['link_status']
    [
      comp['ead_id'], comp['title'], comp['ref_id'], comp['component_id'], comp['report_no'], comp['dates'].join('; '), status,
      joined(as_links), joined(matched.map { |b| b['bib'] }),
      joined(matched.flat_map { |b| b['figgy'].map { |f| "#{b['bib']}: #{f['manifest']}" } }),
      joined(matched.flat_map { |b| b['links'].map { |u| "#{b['bib']}: #{u}#{dead(links.fetch(u, {}))}" } }),
      joined(unlinked.map { |f| f['manifest'] }),
      joined(bibs.select { |b| b['status'] == 'possible' }.map { |b| b['bib'] }),
      joined(flags, '; '),
      "https://findingaids.princeton.edu/catalog/#{comp['ref_id']}"
    ]
  end

  def bib_row(comp, bib)
    links = @data['link_status']
    [
      comp['ead_id'], comp['ref_id'], bib['bib'], bib['status'], bib['basis'], bib['title'], bib['year'], bib['format'],
      py_falsy?(bib['series']) ? nil : bib['series'], py_falsy?(bib['call']) ? nil : bib['call'],
      joined(bib['figgy'].map { |f| f['manifest'] }),
      joined(bib['links'].map { |u| "#{u}#{dead(links.fetch(u, {}))}" }),
      "https://catalog.princeton.edu/catalog/#{bib['bib']}", py_falsy?(bib['thesis']) ? nil : bib['thesis']
    ]
  end

  def figgy_row(comp, fig)
    [
      comp['ead_id'], comp['ref_id'], fig['id'], fig['status'], fig['basis'], fig['linked'], fig['title'],
      joined(fig['call_numbers'] || [], '; '), joined(fig['source_ids'] || [], '; '),
      fig['ark'], fig['state'], fig['type'], fig['manifest'], "#{FIGGY}/catalog/#{fig['id']}"
    ]
  end

  def sheet_rows(xlsx, name)
    xlsx.sheet(name).each_row_streaming(pad_cells: true, offset: 1).map { |row| row.map { |cell| cell&.value } }
  end

  def load_earlier(ead, path)
    xlsx = Roo::Excelx.new(path)
    recon = sheet_rows(xlsx, 'Reconciliation').filter_map do |r|
      next if py_falsy?(r[1])

      title, ref, cid, rn, date, status, as_links, bibs, manifests, links, unlinked, poss, flags, fa = r.values_at(0..13)
      [ead, title, ref, cid, rn, date, status, as_links, bibs, manifests, links, unlinked, poss, flags, fa]
    end
    bibs = sheet_rows(xlsx, 'Bibs').reject { |r| py_falsy?(r[0]) }.map { |r| [ead, *r] }
    figgy = sheet_rows(xlsx, 'Figgy objects').reject { |r| py_falsy?(r[0]) }.map { |r| [ead, *r] }
    pulled = xlsx.sheet('Summary').cell(3, 1).to_s[/Data pulled (\S+)/, 1] || 'earlier'
    [recon, bibs, figgy, pulled]
  end

  def merge_earlier
    @replace.each do |spec|
      ead, path = spec.split('=', 2)
      recon, bibs, figgy, pulled = load_earlier(ead, path)
      @earlier[ead] = pulled
      @recon = @recon.reject { |r| r[0] == ead } + recon
      @bib_rows = @bib_rows.reject { |r| r[0] == ead } + bibs
      @figgy_rows = @figgy_rows.reject { |r| r[0] == ead } + figgy
    end
    @recon = stable_sort(@recon) { |r| [@order[r[0]], natural(r[2])] }
    @bib_rows = stable_sort(@bib_rows) { |r| [@order[r[0]], natural(r[1])] }
    @figgy_rows = stable_sort(@figgy_rows) { |r| [@order[r[0]], natural(r[1])] }
  end

  def cell_type(value)
    case value
    when Integer then :integer
    when Float then :float
    else :string
    end
  end

  def styles_for(workbook)
    s = workbook.styles
    {
      header: s.add_style(b: true, fg_color: 'FFFFFFFF', bg_color: 'FF1F4E78', alignment: TOP_WRAP),
      wrap: s.add_style(alignment: TOP_WRAP),
      link: s.add_style(fg_color: 'FF0563C1', u: true, alignment: TOP_WRAP),
      check: s.add_style(fg_color: 'FF006100', alignment: { horizontal: :center, vertical: :top }),
      title: s.add_style(b: true, sz: 12),
      bold: s.add_style(b: true),
      bold_wrap: s.add_style(b: true, alignment: TOP_WRAP),
      status: STATUS_COLORS.transform_values { |c| s.add_style(bg_color: c, alignment: TOP_WRAP) }
    }
  end

  def link?(value)
    value.is_a?(String) && value.start_with?('http') && !value.include?("\n")
  end

  def freeze(sheet, cell)
    sheet.sheet_view.pane do |pane|
      pane.top_left_cell = cell
      pane.state = :frozen
      pane.x_split = 3
      pane.y_split = 1
      pane.active_pane = :bottom_right
    end
  end

  def data_sheet(workbook, styles, name, headers, widths, rows, opts = {})
    link_cols = opts.fetch(:link_cols, [])
    sheet = workbook.add_worksheet(name: name)
    sheet.add_row(headers, style: styles[:header], types: :string, height: opts[:header_height])
    rows.each_with_index do |row, i|
      cell_styles = row.each_with_index.map { |v, c| cell_style(styles, v, c + 1, link_cols, opts) }
      sheet.add_row(row, types: row.map { |v| cell_type(v) }, style: cell_styles, escape_formulas: true)
      link_cols.each do |col|
        value = row[col - 1]
        sheet.add_hyperlink(location: value, ref: "#{Axlsx.col_ref(col - 1)}#{i + 2}") if link?(value)
      end
    end
    sheet.column_widths(*widths)
    freeze(sheet, 'D2')
    sheet.auto_filter = "A1:#{Axlsx.col_ref(headers.length - 1)}#{rows.length + 1}"
    sheet
  end

  def cell_style(styles, value, col, link_cols, opts)
    return styles[:status][value] || styles[:wrap] if col == opts[:status_col]
    return styles[:check] if opts[:check_cols]&.include?(col)
    return styles[:link] if link_cols.include?(col) && link?(value)

    styles[:wrap]
  end

  def write_full(out_path)
    package = Axlsx::Package.new(use_autowidth: false)
    workbook = package.workbook
    styles = styles_for(workbook)
    summary = workbook.add_worksheet(name: 'Summary')
    data_sheet(workbook, styles, 'Reconciliation', FULL_HEADERS, FULL_WIDTHS, @recon, link_cols: [15], status_col: 7)
    data_sheet(workbook, styles, 'Bibs', BIB_HEADERS, BIB_WIDTHS, @bib_rows, link_cols: [13])
    data_sheet(workbook, styles, 'Figgy objects', FIGGY_HEADERS, FIGGY_WIDTHS, @figgy_rows, link_cols: [13, 14])
    write_summary(summary, styles)
    package.serialize(out_path)
  end

  def range(col)
    "Reconciliation!#{col}2:#{col}#{@recon.length + 1}"
  end

  def summary_counts
    flags = range('N')
    [
      ['Components', "=COUNTA(#{range('C')})"],
      ['ArchivesSpace and catalog link the same figgy object(s)', "=COUNTIF(#{range('G')},\"Agree\")"],
      ['ArchivesSpace and catalog link DIFFERENT figgy objects', "=COUNTIF(#{range('G')},\"Different\")"],
      ['Figgy link in catalog only', "=COUNTIF(#{range('G')},\"Catalog only\")"],
      ['Figgy link in ArchivesSpace only', "=COUNTIF(#{range('G')},\"ArchivesSpace only\")"],
      ['No figgy link in either', "=COUNTIF(#{range('G')},\"None\")"],
      ['Components with matching figgy objects linked from neither', "=COUNTIF(#{range('L')},\"http*\")"],
      ['Components with at least one matched bib', "=COUNTA(#{range('I')})"],
      ['Components with more than one matched bib', "=COUNTIF(#{flags},\"* bibs*\")"],
      ['Components with possible bibs to review', "=COUNTA(#{range('M')})"],
      ['Components whose matched catalog record is a thesis', "=COUNTIF(#{flags},\"*Matched record is a thesis*\")"],
      ['Components with a DataSpace copy (senior thesis) linked from the catalog', "=COUNTIF(#{flags},\"*DataSpace*\")"],
      ['Components with no title ("undated")', "=COUNTIF(#{flags},\"*Title missing*\")"]
    ]
  end

  def collection_row(ead, titles)
    crit = "#{range('A')},\"#{ead}\""
    count = ->(col, value) { "=COUNTIFS(#{crit},#{range(col)},\"#{value}\")" }
    ["#{ead}: #{titles[ead]}", "=COUNTIF(#{crit})", count.call('G', 'Agree'), count.call('G', 'Different'),
     count.call('G', 'Catalog only'), count.call('G', 'ArchivesSpace only'), count.call('G', 'None'),
     count.call('L', 'http*'), count.call('I', '<>'), count.call('M', '<>')]
  end

  def summary_notes
    earlier = @earlier.map do |ead, pulled|
      "#{ead}: rows on every sheet come from the earlier #{ead}-only report (data pulled #{pulled}), which also used " \
        'collection-specific matching; its Summary sheet describes how.'
    end
    [
      'How matches were made',
      'Report numbers come from the top container indicator ("Item Report No. CS-TR-424-93" → CS-TR-424-93), or the ' \
      'component id where there is no container. They are compared token by token (ignoring punctuation and leading ' \
      "zeros) with the bib's technical report numbers, call numbers and series numbering; LC call numbers are ignored.",
      "Bibs: each component title (trailing dates removed) was searched in the catalog's title index. A bib is a match " \
      'when the normalized title similarity is ≥ 0.92 (below 0.97, only if the ArchivesSpace title has at least 5 words ' \
      'and no substantive word of either title is missing from the other; otherwise "possible", with the conflicting ' \
      'words shown) and it was published by Princeton or within 2 years of the ArchivesSpace date, or when the report ' \
      'number matches and the title is ≥ 0.82 (≥ 0.50 for report numbers with letters, e.g. PM-S 32). Weaker ' \
      'candidates appear as "possible". Bibs found for one component are also compared with its siblings in the same ' \
      'collection ("found for sibling").',
      'Figgy objects: matched when the figgy source metadata ID is the component ref_id or a matched bib ID, or the ' \
      'figgy title is ≥ 0.92 similar with the same word check (0.82–0.92 = possible). The catalog displays figgy ' \
      'objects attached by source metadata ID, so those count as "linked from the catalog".',
      'ST1 (Robert Maillart Duplicate Archive) is boxes and folders of photographs and correspondence rather than ' \
      'reports, so it was checked only for ArchivesSpace digital objects and figgy objects made from its ref_ids, not ' \
      'searched by title.',
      *earlier,
      "Figgy's public search shows only public objects; private or in-process figgy objects would not appear here.",
      'Many matched catalog records are Princeton theses (Ph.D., M.S.E. or senior theses), flagged "Matched record is ' \
      'a thesis". In this period a thesis was often issued as a numbered technical report, and some thesis records ' \
      'carry the report number, so these are kept as matches; whether thesis and report are the same text can only be ' \
      'confirmed from the items.',
      'Catalog records whose ID starts with "dsp" or that link to a DataSpace ark are senior theses in DataSpace, not ' \
      'figgy objects; they are flagged but do not count as figgy links.',
      'Matches rejected on review are listed in rejected_matches.tsv; they stay on the Bibs sheet as "rejected" with ' \
      'the reason and are left out of the Reconciliation sheet.',
      '856 links on matched bibs were requested once; "[dead link]" marks an error status or no response.',
      'Column G colors on Reconciliation: green = agree, red = different objects, yellow = one side only, grey = none.'
    ]
  end

  def write_summary(summary, styles)
    formula = ->(values, style = nil) { summary.add_row(values, types: :string, escape_formulas: false, style: style) }
    formula.call(['ENG digital object reconciliation', nil], [styles[:title], nil])
    formula.call(['Repository: Lewis Science and Engineering Library (ENG, /repositories/9): all 30 resources', nil])
    formula.call(["Data pulled #{@data['pulled']} from the ArchivesSpace API, catalog.princeton.edu and " \
                  'figgy.princeton.edu (public search only)', nil])
    formula.call([nil, nil])
    summary_counts.each { |row| formula.call(row) }
    formula.call([nil, nil])
    formula.call(['By collection', 'Components', 'Agree', 'Different', 'Catalog only', 'ArchivesSpace only', 'None',
                  'Figgy linked from neither', 'Matched bib', 'Possible bib'], styles[:header])
    first = summary.rows.length + 1
    titles = @data['resources'].to_h { |r| [r['ead_id'], r['title']] }
    @order.each_key { |ead| formula.call(collection_row(ead, titles), [styles[:wrap]] + ([nil] * 9)) }
    last = summary.rows.length
    totals = (1..9).map { |c| "=SUM(#{Axlsx.col_ref(c)}#{first}:#{Axlsx.col_ref(c)}#{last})" }
    formula.call(['Total', *totals], styles[:bold])
    summary.add_row([])
    summary_notes.each_with_index do |note, i|
      summary.add_row([note], types: :string, style: i.zero? ? styles[:bold_wrap] : styles[:wrap])
    end
    summary.column_widths(70, *([13] * 10))
  end

  def stakeholder_marks(flags, checks)
    checks.map do |_, _, test|
      if test
        test.call(flags) ? '✓' : nil
      else
        joined(flags.split('; ').reject { |f| f.empty? || f.match?(KNOWN_FLAG) }, '; ')
      end
    end
  end

  def write_stakeholder(out_path)
    other = @recon.any? { |r| (r[13] || '').split('; ').any? { |f| !f.empty? && !f.match?(KNOWN_FLAG) } }
    checks = CHECKS + (other ? [['Other flags', 40, nil]] : [])
    rows = @recon.map { |r| r[0, 11] + [r[12], r[14]] + stakeholder_marks(r[13] || '', checks) }
    package = Axlsx::Package.new(use_autowidth: false)
    workbook = package.workbook
    styles = styles_for(workbook)
    check_cols = (14..(13 + CHECKS.length)).to_a
    data_sheet(workbook, styles, 'Reconciliation', STAKEHOLDER_HEADERS + checks.map(&:first),
               STAKEHOLDER_WIDTHS + checks.map { |c| c[1] }, rows,
               link_cols: [8, 13], status_col: 7, check_cols: check_cols, header_height: 58)
    package.serialize(out_path)
    puts "stakeholder version -> #{out_path}"
  end
end

if $PROGRAM_NAME == __FILE__
  options = { replace: [], rejected: File.join(__dir__, 'rejected_matches.tsv') }
  parser = OptionParser.new do |o|
    o.banner = 'Usage: build_workbook.rb RESULTS_JSON OUT_XLSX [options]'
    o.on('--replace EAD=WORKBOOK', "take this collection's rows from an earlier single-collection report") do |v|
      options[:replace] << v
    end
    o.on('--stakeholder XLSX', 'also write the one-sheet stakeholder layout here') { |v| options[:stakeholder] = v }
    o.on('--rejected TSV', 'tab-separated ref_id, bib, reason of matches rejected on review') { |v| options[:rejected] = v }
  end
  parser.parse!
  abort(parser.help) unless ARGV.length == 2
  WorkbookBuilder.new(ARGV[0], replace: options[:replace], rejected_path: options[:rejected])
                 .build(ARGV[1], stakeholder: options[:stakeholder])
end
