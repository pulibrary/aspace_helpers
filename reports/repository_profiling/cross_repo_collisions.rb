require 'csv'
require_relative '../../helper_methods'

OUT_DIR = ENV.fetch('OUT_DIR', __dir__)

FIELDS = {
  'resource' => {
    'identifier' => ->(j) { [j['id_0'], j['id_1'], j['id_2'], j['id_3']].compact.reject(&:empty?).join('.') },
    'ead_id' => ->(j) { j['ead_id'] }
  },
  'accession' => {
    'identifier' => ->(j) { [j['id_0'], j['id_1'], j['id_2'], j['id_3']].compact.reject(&:empty?).join('.') }
  },
  'digital_object' => {
    'digital_object_id' => ->(j) { j['digital_object_id'] }
  },
  'classification' => {
    'identifier' => ->(j) { j['identifier'] }
  },
  'top_container' => {
    'barcode' => ->(j) { j['barcode'] }
  }
}.freeze

def each_record(repo_uri, type)
  seen = Set.new
  page = 1
  loop do
    res = @client.get("#{repo_uri}/search", query: { 'type[]' => type, page: page, page_size: 250 }).parsed
    results = res['results'] || []
    fresh = results.reject { |d| seen.include?(d['uri']) }
    break if fresh.empty?

    fresh.each do |doc|
      seen << doc['uri']
      yield doc['uri'], JSON.parse(doc['json'])
    end
    break if page >= res['last_page'].to_i

    page += 1
  end
  seen.size
end

aspace_login
warn "Logged in as #{ENV.fetch('ASPACE_USER', nil)} at #{ENV.fetch('ASPACE_URL', nil)}"

repos = @client.get('repositories').parsed
codes = repos.to_h { |r| [r['uri'], r['repo_code']] }

# index[[type, field, normalized_value]] = [[repo_uri, record_uri, raw_value], ...]
index = Hash.new { |h, k| h[k] = [] }
counts = []

repos.each do |repo|
  FIELDS.each do |type, fields|
    n = each_record(repo['uri'], type) do |uri, json|
      fields.each do |field, getter|
        raw = getter.call(json).to_s.strip
        next if raw.empty?

        index[[type, field, raw.downcase.gsub(/\s+/, ' ')]] << [repo['uri'], uri, raw]
      end
    end
    counts << [repo['repo_code'], type, n]
    warn "#{repo['repo_code']} #{type}: #{n}"
  end
end

cross_rows = []
within_rows = []
index.each do |(type, field, norm), hits|
  repos_hit = hits.map(&:first).uniq
  row = [type, field, norm, hits.map(&:last).uniq.join(' | '),
         repos_hit.map { |r| codes[r] }.join(' | '), hits.size, hits.map { |h| h[1] }.join(' | ')]
  if repos_hit.size > 1
    cross_rows << row
  elsif hits.size > 1
    within_rows << row
  end
end

header = %w[type field normalized_value raw_values repositories record_count record_uris]
CSV.open(File.join(OUT_DIR, 'cross_repo_collisions.csv'), 'w') do |csv|
  csv << header
  cross_rows.sort.each { |r| csv << r }
end
CSV.open(File.join(OUT_DIR, 'within_repo_duplicates.csv'), 'w') do |csv|
  csv << header
  within_rows.sort.each { |r| csv << r }
end
CSV.open(File.join(OUT_DIR, 'record_counts.csv'), 'w') do |csv|
  csv << %w[repo_code type count]
  counts.each { |r| csv << r }
end

puts "\nCross-repository collisions:"
cross_rows.group_by { |r| r[0..1] }.each { |(t, f), rows| puts "  #{t}.#{f}: #{rows.size}" }
puts "  none" if cross_rows.empty?
puts "\nWithin-repository duplicates:"
within_rows.group_by { |r| r[0..1] }.each { |(t, f), rows| puts "  #{t}.#{f}: #{rows.size}" }
puts "  none" if within_rows.empty?
