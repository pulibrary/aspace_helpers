# frozen_string_literal: true

# Stage 1 of the LCSH reconciliation: export every subject record.
#
# Differs from data_fixes/subject_remediation/get_subjects.rb in three ways:
#
#   1. Batches via id_set (paginate_endpoint) rather than one GET per subject.
#      The old script issued ~17k requests; this issues ~68.
#   2. Exports authority_id, which the old script omits. It is both an input
#      (an existing LCCN is free validation) and an output (stage 5 writes it back).
#   3. Emits terms as JSON rather than the lossy "term (type)" string, which is
#      ambiguous for terms that contain parentheses -- e.g. "Athens (Greece)".
#
# Read-only. Run against production:
#   bundle exec ruby get_subjects_full.rb >> get_subjects_full.log 2>&1 &

require 'archivesspace/client'
require 'active_support/all'
require 'json'
require 'csv'
require_relative '../../../helper_methods.rb'
require_relative 'aspace_connection'

ENVIRONMENT = ASpaceConnection.environment # set LCSH_ENVIRONMENT=staging|production
OUTPUT_FILE = File.join(__dir__, 'subjects_full.csv')

@client = ASpaceConnection.connect(ENVIRONMENT)

puts "Process started: #{Time.now} (environment: #{ENVIRONMENT})"

subject_ids = @client.get('/subjects', { query: { all_ids: true } }).parsed
puts "#{subject_ids.count} subjects to fetch"

subjects = paginate_endpoint(subject_ids, subject_ids.count, '/subjects', [])
puts "#{subjects.count} subjects fetched"

CSV.open(OUTPUT_FILE, 'w',
         write_headers: true,
         headers: %w[uri title source authority_id vocabulary used created
                     last_modified_by term_count terms_json]) do |csv|
  subjects.each do |subject|
    terms = subject['terms'] || []
    csv << [
      subject['uri'],
      subject['title'],
      subject['source'],
      subject['authority_id'],
      subject['vocabulary'],
      # empty means the subject is linked from no repository, i.e. unused
      (subject['used_within_repositories'] || []).to_json,
      subject.dig('create_time') || subject.dig('created_by'),
      subject['last_modified_by'],
      terms.count,
      terms.to_json
    ]
  end
end

puts "Wrote #{subjects.count} rows to #{OUTPUT_FILE}"
puts "Process ended: #{Time.now}"
