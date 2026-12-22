require 'archivesspace/client'
require 'json'
require 'csv'
require 'fileutils'
require_relative '../../helper_methods.rb'

ENVIRONMENT = (ARGV[0] || 'staging').to_sym
WRITE = ARGV[1] == 'write'
NEW_TYPE = 'oversize folder'.freeze
INPUT = File.join(__dir__, '..', 'Oversize folders cleanup - Mudd materials ready for cleanup.csv')
EXCLUDED = %w[
  /repositories/4/top_containers/112291
  /repositories/4/top_containers/112292
  /repositories/4/top_containers/112294
  /repositories/4/top_containers/112295
  /repositories/4/top_containers/68581
].freeze

abort 'Usage: oversize_folders_cleanup.rb staging|production [write]' unless %i[staging production].include?(ENVIRONMENT)
ENVIRONMENT == :production ? aspace_login : aspace_staging_login
abort "Refusing to run as #{ENV['ASPACE_USER']}" if %w[alma_admin admin].include?(ENV['ASPACE_USER'])

stamp = Time.now.strftime('%Y%m%d%H%M%S')
mode = WRITE ? 'write' : 'dry_run'
report_path = File.join(__dir__, "oversize_folders_#{ENVIRONMENT}_#{mode}_#{stamp}.csv")
backup_dir = File.join(__dir__, "backup_#{ENVIRONMENT}_#{stamp}")
FileUtils.mkdir_p(backup_dir) if WRITE

puts "Process started: #{Time.now} (#{ENVIRONMENT}, #{mode})"

def linked_aos(top_container_uri)
  repo = top_container_uri[%r{^/repositories/\d+}]
  page = 1
  uris = []
  loop do
    result = @client.get("#{repo}/search", query: {
                           q: "top_container_uri_u_sstr:\"#{top_container_uri}\"", 'type[]' => 'archival_object',
      page: page, page_size: 250
                         }).parsed
    uris.concat(result['results'].map { |r| r['uri'] })
    break if page >= result['last_page'].to_i

    page += 1
  end
  uris.uniq.sort_by { |u| u.split('/').last.to_i }
end

rows = CSV.read(INPUT, headers: true, encoding: 'bom|utf-8')
report = CSV.open(report_path, 'w', encoding: 'utf-8')
report << ['collection code', 'collection title', 'top_container uri', 'old type', 'old indicator',
           'new type', 'new indicator', 'container profile (unchanged)', 'linked AO count', 'linked AO uris',
           'status', 'notes']
counts = Hash.new(0)

rows.each do |row|
  uri = row['container uri']
  base = [row['collection code'], row['collection title'], uri]
  if EXCLUDED.include?(uri)
    report << (base + [row['container type'], row['container indicator'], '', '', row['container profile'],
                       '', '', 'excluded', 'held back for manual review by archives staff'])
    counts['excluded'] += 1
    next
  end

  record = @client.get(uri).parsed
  aos = linked_aos(uri)
  digits = record['indicator'].to_s.scan(/\d+/)
  new_indicator = digits.size == 1 ? digits.first : nil
  problems = []
  problems << "indicator in ASpace is now '#{record['indicator']}'" if record['indicator'] != row['container indicator']
  problems << "type in ASpace is now '#{record['type']}'" if record['type'] != row['container type']
  problems << 'indicator does not contain exactly one number' unless new_indicator
  old = [record['type'], record['indicator']]

  status = if problems.any?
             'skipped'
           elsif !WRITE
             'would update'
           else
             File.write(File.join(backup_dir, "#{uri.tr('/', '_')}.json"), JSON.pretty_generate(record))
             record['indicator'] = new_indicator
             record['type'] = NEW_TYPE
             post = @client.post(uri, record)
             after = @client.get(uri).parsed
             if post.status_code == 200 && after['indicator'] == new_indicator && after['type'] == NEW_TYPE
               'updated'
             else
               problems << "post #{post.status_code}: #{post.body.to_s[0, 200]}"
               'error'
             end
           end
  counts[status] += 1
  report << (base + old + [NEW_TYPE, new_indicator, row['container profile'], aos.size, aos.join('; '),
                           status, problems.join('; ')])
  puts "#{uri}: #{status} #{problems.join('; ')}"
rescue StandardError => e
  counts['error'] += 1
  report << (base + [row['container type'], row['container indicator'], NEW_TYPE, '', row['container profile'],
                     '', '', 'error', "#{e.class}: #{e.message}"])
  puts "#{uri}: ERROR #{e.class}: #{e.message}"
end

report.close
puts counts.inspect
puts "Report: #{report_path}"
puts "Process ended: #{Time.now}"
