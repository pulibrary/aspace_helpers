# frozen_string_literal: true

require 'fileutils'
require 'json'

INPUT = ARGV[0] || Dir[File.join(__dir__, 'context_evidence_*.jsonl')].max
OUT_DIR = File.join(__dir__, 'context_review')
BATCH_SIZE = (ARGV[1] || 320).to_i
STAMP = File.basename(INPUT.to_s, '.jsonl').sub('context_evidence', '').sub(/\A_/, '')

def clip(text, size) = text.to_s.length > size ? "#{text.to_s[0, size]}…" : text.to_s

def block(item)
  lc = item['lc'] || {}
  lines = ["### #{item['uri']}",
           "OURS: \"#{item['heading']}\" (source #{item['source']}; dates #{item['agent_dates'] || '-'})"]
  lines << "  agent note: #{clip(item['agent_notes'], 400)}" unless item['agent_notes'].to_s.empty?
  lines << "  linked records: #{item['linked_total']}"
  Array(item['linked']).each do |rec|
    lines << "  - [#{rec['role']}#{"/#{rec['relator']}" if rec['relator']}] \"#{clip(rec['title'], 160)}\" (#{rec['dates'] || 'no date'})"
    lines << "    note: #{clip(rec['notes'], 350)}" unless rec['notes'].to_s.empty?
    next unless rec['collection']

    coll = rec['collection']
    lines << "    collection #{coll['id']} \"#{clip(coll['title'], 120)}\" (#{coll['dates'] || 'no date'}): #{clip(coll['notes'], 350)}"
  end
  lines << "LC: \"#{lc['label']}\" #{item['lc_uri']}"
  Array(lc['sources']).each { |s| lines << "  source: #{clip(s, 300)}" }
  lines << "  variants: #{lc['variants'].join(' | ')}" if Array(lc['variants']).any?
  %w[birth death birth_place occupations fields locales affiliations].each do |key|
    lines << "  #{key}: #{lc[key].join(' | ')}" if Array(lc[key]).any?
  end
  wd = item['wikidata']
  if wd
    lines << "WIKIDATA #{wd['wikidata']} (linked to this LC record): #{wd['description'] || 'no description'}"
    lines << "  born #{wd['birth'] || '?'}; died #{wd['death'] || '?'}"
    %w[occupations employers schools countries].each { |key| lines << "  #{key}: #{wd[key].join(' | ')}" if Array(wd[key]).any? }
  end
  lines.join("\n")
end

items = File.foreach(INPUT, encoding: 'utf-8').map { |l| JSON.parse(l) }
FileUtils.mkdir_p(OUT_DIR)
items.each_slice(BATCH_SIZE).with_index(1) do |slice, i|
  name = STAMP.empty? ? format('batch_%02d.txt', i) : format('batch_%s_%02d.txt', STAMP, i)
  File.write(File.join(OUT_DIR, name), slice.map { |item| block(item) }.join("\n\n"))
end
puts "#{items.size} items in #{(items.size.to_f / BATCH_SIZE).ceil} batches -> #{OUT_DIR}"
