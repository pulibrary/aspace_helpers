require 'archivesspace/client'
require 'csv'
require 'json'
require 'set'
require_relative '../../helper_methods.rb'

out = ARGV[0] || "link_candidates.csv"
progress_file = "#{out}.progress"
BATCH = 250
AGENT_BATCH = 25
LINKISH = /href|http|www\./i
RECORD_TYPES = %w[resources archival_objects digital_objects digital_object_components accessions].freeze
AGENT_TYPES = %w[people corporate_entities families].freeze

@client = aspace_login
done = File.exist?(progress_file) ? File.readlines(progress_file, chomp: true).to_set : Set.new

def fetch(endpoint, query, attempts = 5)
  attempts.times do |i|
    response = @client.get(endpoint, { query: query })
    return response.parsed if response.status_code == 200

    warn "#{Time.now} #{endpoint} returned #{response.status_code}, retry #{i + 1}"
    sleep(2**i)
  rescue StandardError => e
    warn "#{Time.now} #{endpoint} #{e.class}: #{e.message}, retry #{i + 1}"
    sleep(2**i)
  end
  raise "giving up on #{endpoint} #{query}"
end

def note_rows(record, notes)
  notes.to_a.filter_map do |note|
    json = note.to_json
    ["note.#{note['type'] || note['jsonmodel_type']}", json] if json.match?(LINKISH)
  end
end

def candidate_rows(record)
  rows = []
  record['file_versions'].to_a.each { |fv| rows << ['file_version.file_uri', fv['file_uri']] }
  rows.concat note_rows(record, record['notes'])
  record['lang_materials'].to_a.each { |lm| rows.concat note_rows(record, lm['notes']) }
  record['external_documents'].to_a.each { |ed| rows << ['external_document.location', ed['location']] }
  rows << ['resource.ead_location', record['ead_location']]
  rows.reject { |_, content| content.nil? || content.strip.empty? }
end

def sweep(endpoint, record_type, repo_id, csv, done, progress, batch_size = BATCH)
  ids = fetch(endpoint, { all_ids: true })
  batches = ids.each_slice(batch_size).to_a
  puts "#{Time.now} #{endpoint}: #{ids.size} records, #{batches.size} batches"
  batches.each_with_index do |batch, i|
    key = "#{endpoint} #{i}"
    next if done.include?(key)

    fetch(endpoint, { id_set: batch }).each do |record|
      candidate_rows(record).each do |field, content|
        csv << [record_type, record['uri'], repo_id, field, content]
      end
    end
    csv.flush
    progress.puts key
    progress.flush
    puts "#{Time.now} #{endpoint} batch #{i + 1}/#{batches.size}" if ((i + 1) % 20).zero?
  end
end

headers = %w[record_type record_uri repo_id field content]
write_headers = !File.exist?(out)
File.open(progress_file, "a") do |progress|
  CSV.open(out, "a", write_headers: write_headers, headers: headers) do |csv|
    repos = ENV["REPOS"] ? ENV["REPOS"].split(",") : get_all_repo_uris.map { |uri| get_repo_id_from_uri(uri) }
    repos.each do |repo_id|
      RECORD_TYPES.each do |type|
        sweep("repositories/#{repo_id}/#{type}", type.chomp('s'), repo_id, csv, done, progress)
      end
    end
    unless ENV["REPOS"]
      AGENT_TYPES.each do |type|
        sweep("agents/#{type}", "agent_#{type}", nil, csv, done, progress, AGENT_BATCH)
      end
    end
  end
end

puts "#{Time.now} done, candidates in #{out}"
