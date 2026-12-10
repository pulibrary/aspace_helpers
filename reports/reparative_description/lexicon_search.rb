require 'nokogiri'
require 'csv'
require_relative 'lexicon_search_config'

EAD_DIR = ENV.fetch('EAD_DIR', File.expand_path('eads', __dir__))
OUTFILE = ENV.fetch('OUTFILE', "lexicon_search_#{Time.now.strftime('%Y%m%d')}.csv")
MODE = ENV.fetch('MODE', 'prefix')

WRAPPERS = %w[p emph lb list item defitem label chronlist chronitem event eventgrp title extref ref].freeze
SKIP = %w[unitid].freeze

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

def digitized?(scope)
  scope.xpath('./did/dao | ./did/daogrp | ./dao | ./daogrp').any? ? 'yes' : 'no'
end

CSV.open(OUTFILE, 'w') do |csv|
  csv << %w[eadid collection_title unittitle cid level dao term field matched_text]
  EADIDS.each do |eadid|
    path = File.join(EAD_DIR, "#{eadid}.EAD.xml")
    unless File.exist?(path)
      warn "missing: #{path}"
      next
    end
    doc = Nokogiri::XML(File.read(path))
    doc.remove_namespaces!
    archdesc = doc.at_xpath('//archdesc')
    coll_title = archdesc.at_xpath('./did/unittitle')&.text.to_s.strip
    doc.xpath('//ead//text()[normalize-space()]').each do |node|
      next if node.ancestors.any? { |a| SKIP.include?(a.name) }

      text = node.text.gsub(/\s+/, ' ').strip
      hits = PATTERNS.select { |_, re| text.match?(re) }.keys
      next if hits.empty?

      comp = node.ancestors('c').first
      scope = comp || archdesc
      unittitle = scope.at_xpath('./did/unittitle')&.text.to_s.gsub(/\s+/, ' ').strip
      hits.each do |term|
        csv << [eadid, coll_title, unittitle, comp ? comp['id'] : '', scope['level'],
                digitized?(scope), term, field_name(node), text]
      end
    end
  end
end
puts "wrote #{OUTFILE}"
