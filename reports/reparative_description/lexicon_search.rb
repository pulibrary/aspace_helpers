require 'nokogiri'
require 'csv'
require_relative 'lexicon_search_config'

EAD_DIR = ENV.fetch('EAD_DIR', File.expand_path('eads', __dir__))
OUTFILE = ENV.fetch('OUTFILE', "lexicon_search_#{Time.now.strftime('%Y%m%d')}.csv")
MODE = ENV.fetch('MODE', 'prefix')
CIDS_FILE = ENV.fetch('CIDS', nil)
CIDS = CIDS_FILE && File.readlines(CIDS_FILE, chomp: true).map(&:strip).grep(/_c/).map { |c| c.sub(/\A(?!aspace_)/, 'aspace_') }.uniq

WRAPPERS = %w[p emph lb list item defitem label chronlist chronitem event eventgrp title extref ref].freeze
SKIP = %w[unitid].freeze
HEADINGS = %w[subject geogname genreform persname corpname famname occupation function title].freeze

def pattern(term)
  return /#{Regexp.escape(term)}/i if MODE == 'substring'

  stem = term.sub(/s\z/, '')
  body =
    if stem.end_with?(' man') then "#{Regexp.escape(stem[0..-3])}[ae]n"
    elsif stem =~ /[^aeiou]y\z/ then "#{Regexp.escape(stem[0..-2])}(?:y|ies)"
    else "#{Regexp.escape(stem)}(?:s|es)?"
    end
  return /\b#{body}\w*/i if MODE == 'prefix'

  /\b#{body}\b/i
end

PATTERNS = TERMS.to_h { |t| [t, pattern(t)] }

def field_name(node)
  el = node.parent
  el = el.parent while WRAPPERS.include?(el.name) && el.parent.element?
  el.name
end

def digitized(scope)
  scope.xpath('./did/dao | ./did/daogrp | ./dao | ./daogrp').any? ? 'yes' : 'no'
end

def headings(scope)
  scope.xpath('./controlaccess//*').select { |el| HEADINGS.include?(el.name) }
       .map { |el| clean(el.text) }
end

def clean(text)
  text.to_s.gsub(/\s+/, ' ').strip
end

def base_row(eadid, coll_title, scope, comp)
  [eadid, coll_title, clean(scope.at_xpath('./did/unittitle')&.text), comp ? comp['id'] : '',
   scope['level'], digitized(scope)]
end

def collection_title(doc)
  clean(doc.at_xpath('//archdesc/did/unittitle')&.text)
end

def matching_terms(text)
  PATTERNS.select { |_, re| text.match?(re) }.keys
end

def skipped?(node)
  node.ancestors.any? { |a| SKIP.include?(a.name) }
end

def component_in(node, wanted)
  comp = node.ancestors('c').first
  [comp, wanted.nil? || wanted.include?(comp&.[]('id'))]
end

def search(eadid, doc, wanted)
  archdesc = doc.at_xpath('//archdesc')
  coll_title = collection_title(doc)
  doc.xpath('//ead//text()[normalize-space()]').each_with_object([]) do |node, rows|
    text = clean(node.text)
    terms = matching_terms(text)
    next if terms.empty? || skipped?(node)

    comp, keep = component_in(node, wanted)
    next unless keep

    prefix = base_row(eadid, coll_title, comp || archdesc, comp)
    rows.concat(terms.map { |term| prefix + [term, field_name(node), text] })
  end
end

def subset_rows(eadid, doc, wanted)
  comps = doc.xpath('//c[@id]').select { |c| wanted.include?(c['id']) }
  return [] if comps.empty?

  hits = search(eadid, doc, comps.to_set { |c| c['id'] }).group_by { |r| r[3] }
  comps.flat_map do |c|
    rows = hits.fetch(c['id']) { [base_row(eadid, collection_title(doc), c, c) + ['', '', '']] }
    rows.map { |r| r + headings(c) }
  end
end

header = %w[eadid collection_title unittitle cid level dao term field matched_text]
wanted = CIDS&.to_set
rows = EADIDS.flat_map do |eadid|
  path = File.join(EAD_DIR, "#{eadid}.EAD.xml")
  unless File.exist?(path)
    warn "missing: #{path}"
    next []
  end
  doc = Nokogiri::XML(File.read(path))
  doc.remove_namespaces!
  wanted ? subset_rows(eadid, doc, wanted) : search(eadid, doc, nil)
end

if wanted
  (CIDS - rows.map { |r| r[3] }).each { |cid| warn "not found: #{cid}" }
  header += (1..(rows.map(&:size).max.to_i - header.size)).map { |i| "heading_#{i}" }
  order = CIDS.each_with_index.to_h
  rows = rows.each_with_index.sort_by { |r, i| [order.fetch(r[3], CIDS.size), i] }.map(&:first)
end

CSV.open(OUTFILE, 'w') do |csv|
  csv << header
  rows.each { |r| csv << r }
end
puts "wrote #{OUTFILE}"
