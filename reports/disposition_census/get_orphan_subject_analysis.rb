require 'archivesspace/client'
require 'active_support/all'
require 'csv'
require 'set'
require_relative '../../helper_methods.rb'

# Which subjects would be left referencing nothing if the cataloged collections
# were deleted?
#
# The disposition recommendation currently retains all subjects on the grounds
# that they are shared vocabulary. That holds only if they are in fact shared.
# These twelve collections reference 28% of every subject in the instance, so
# the assumption is worth testing rather than asserting.
#
# Same method as the agent analysis in get_cataloged_disposition_analysis.rb:
# ask the staff index, per subject, which records link to it, and check whether
# any of them lie outside the collections being disposed of. Field is
# `subject_uris`, validated against a known case.
#
# Requires cataloged_subject_uris.txt and cataloged_collections.csv, both
# written by get_cataloged_disposition_analysis.rb.
#
# Writes orphan_subjects.csv. Every call is a GET.

aspace_login
puts "Process started: #{Time.now}"

BATCH_SIZE = 250

disposed_uris = CSV.read(File.join(__dir__, 'cataloged_collections.csv'),
                         headers: true, encoding: 'UTF-8')
                   .map { |row| row['uri'] }.to_set
puts "Collections in the disposal set: #{disposed_uris.count}"

subject_uris = File.readlines(File.join(__dir__, 'cataloged_subject_uris.txt'))
                   .map(&:strip).reject(&:empty?)
puts "Subjects to check: #{subject_uris.count}"

def linking_records(subject_uri)
  records = []
  page = 1
  loop do
    result = @client.get('/search', query: {
                           q: %(subject_uris:"#{subject_uri}"),
                           fields: %w[uri primary_type resource],
                           page: page,
                           page_size: BATCH_SIZE
                         }).parsed
    result['results'].to_a.each do |record|
      records << [record['uri'], Array(record['resource']).first]
    end
    break if page >= result['last_page'].to_i || result['results'].to_a.empty?

    page += 1
  end
  records
end

would_orphan = 0
checked = 0
errors = 0

CSV.open(File.join(__dir__, 'orphan_subjects.csv'), 'w',
         write_headers: true,
         headers: %w[subject_uri total_links links_inside links_outside would_orphan]) do |csv|
  subject_uris.each do |subject_uri|
    begin
      records = linking_records(subject_uri)
    rescue StandardError => e
      errors += 1
      puts "  #{subject_uri}: #{e.class} #{e.message.to_s[0, 60]}"
      next
    end

    inside, outside = records.partition do |uri, resource_uri|
      disposed_uris.include?(uri) || disposed_uris.include?(resource_uri)
    end
    orphan = outside.empty? && records.any?
    would_orphan += 1 if orphan
    checked += 1

    csv << [subject_uri, records.count, inside.count, outside.count, orphan]
    csv.flush
    puts "  #{checked}/#{subject_uris.count} checked, #{would_orphan} would orphan" if (checked % 500).zero?
  end
end

rows = CSV.read(File.join(__dir__, 'orphan_subjects.csv'), headers: true)
unlinked = rows.count { |row| row['total_links'].to_i.zero? }

puts
puts 'Subject orphan analysis'
puts '-' * 66
puts format('  subjects referenced by the %2d collections     %6d', disposed_uris.count, rows.count)
puts format('  would be left referencing nothing             %6d  (%.1f%%)',
            would_orphan, 100.0 * would_orphan / [rows.count, 1].max)
puts format('  still linked elsewhere, so genuinely shared   %6d', rows.count - would_orphan - unlinked)
puts format('  already linked to nothing                     %6d', unlinked)
puts
puts 'Link-count distribution among those that would orphan:'
orphans = rows.select { |row| row['would_orphan'] == 'true' }
orphans.group_by { |row| [row['total_links'].to_i, 10].min }
       .sort_by { |bucket, _| bucket }
       .each do |bucket, group|
  label = bucket >= 10 ? '10+' : bucket.to_s
  puts format('  linked to %-4s records  %6d subjects', label, group.count)
end
puts
puts "errors: #{errors}" if errors.positive?
puts "Process finished: #{Time.now}"
