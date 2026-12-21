# frozen_string_literal: true

require 'csv'
require 'json'

evidence_path, *verdict_paths = ARGV
abort 'usage: ruby attach_lc_uris.rb <context_evidence.jsonl> <verdicts.csv>...' if evidence_path.nil? || verdict_paths.empty?

lc_uri = File.foreach(evidence_path, encoding: 'utf-8').to_h do |l|
  e = JSON.parse(l)
  [e['uri'], e['lc_uri']]
end

verdict_paths.each do |path|
  rows = CSV.parse(File.read(path, encoding: 'bom|utf-8').delete("\r"), headers: true).map(&:to_h)
  missing = rows.count { |r| lc_uri[r['uri']].nil? }
  CSV.open(path, 'w', write_headers: true, headers: %w[uri lc_uri verdict reason]) do |csv|
    rows.each { |r| csv << [r['uri'], r['lc_uri'] || lc_uri[r['uri']], r['verdict'], r['reason']] }
  end
  puts "#{path}: #{rows.size} verdicts, #{missing} without evidence"
end
