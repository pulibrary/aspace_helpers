# frozen_string_literal: true

# Stage 5 of the LCSH reconciliation: write the tier 1 splits back to ArchivesSpace.
#
# Tier 1 is structural only -- the same heading, split into correctly typed terms,
# with case and trailing-period import artifacts normalized to LC's authorized form.
# Nothing here changes what a heading says; superseded and variant forms were routed
# to the tier 3 report instead.
#
# Run against staging first and confirm in the UI before setting LCSH_ENVIRONMENT=production:
#
#   bundle exec ruby apply_terms.rb >> apply_terms.log 2>&1 &
#
# LIMIT is there so the first run touches a handful of records rather than thousands;
# set it to nil once a sample looks right.

require 'archivesspace/client'
require 'active_support/all'
require 'json'
require 'csv'
require_relative '../../../helper_methods.rb'
require_relative 'aspace_connection'
require_relative 'duplicate_detector'
require_relative 'hold_list'

# ---- Configuration: edit these per run ----
ENVIRONMENT = ASpaceConnection.environment # set LCSH_ENVIRONMENT=staging|production
# plan_merges.rb writes tier1_after_merges.csv: the tier 1 rows minus those about to
# be deleted by a merge and minus the case-only no-ops. Prefer it when present, so
# running the pipeline in order does the right thing without further configuration.
# ARGV[0] overrides the input, which is how a retry file is fed back in.
INPUT_PATH = ARGV[0] || [File.join(__dir__, 'tier1_after_merges.csv'),
                         File.join(__dir__, 'headings_tier1_apply.csv')].find { |path| File.exist?(path) }
# Timestamped so a later pass never overwrites an earlier pass's record.
LOG_PATH = File.join(__dir__, "apply_terms_log_#{Time.now.strftime('%Y%m%d_%H%M%S')}.csv")
LIMIT = nil # nil for all rows
WRITE_AUTHORITY_ID = true # record the id.loc.gov URI when the heading is established
# -------------------------------------------

@client = ASpaceConnection.connect(ENVIRONMENT)

abort 'No tier 1 input found; run classify_headings.rb (and ideally plan_merges.rb) first.' if INPUT_PATH.nil?
puts "Input: #{File.basename(INPUT_PATH)}"

rows = CSV.parse(File.read(INPUT_PATH, encoding: 'bom|utf-8'), headers: true)
rows = rows.first(LIMIT) if LIMIT

puts "Process started: #{Time.now} (environment: #{ENVIRONMENT}, #{rows.count} rows)"

MAX_RETRIES = 3

# ArchivesSpace goes through transient windows where the client raises rather than
# returning a response -- a full run hit 417 consecutive IndexErrors followed by an
# OpenSSL error, then recovered on its own. Without a retry those rows are simply
# lost, so wrap each call the way reports/aspace2alma/get_MARCxml.rb does.
def with_retries(label)
  attempts = 0
  begin
    yield
  rescue StandardError => e
    attempts += 1
    raise e if attempts > MAX_RETRIES

    warn "  retry #{attempts}/#{MAX_RETRIES} for #{label} after #{e.class}: #{e.message}"
    sleep(attempts * 2)
    retry
  end
end

log = CSV.open(LOG_PATH, 'w')
log << %w[uri category before after authority_id status]

HELD = HoldList.uris
rows.each_with_index do |row, i|
  uri = row['uri']
  if HELD.include?(uri) # plan_merges.rb already leaves these out; this is the backstop
    log << [uri, row['category'], nil, nil, nil, 'SKIPPED: on hold list']
    next
  end
  # Parsed defensively: this sits outside the per-row begin/rescue below, so an
  # unparseable cell used to abort the whole run rather than skip one record. A stale
  # review file with an older column set did exactly that, 351 rows in.
  proposed = begin
    JSON.parse(row['proposed_terms_json'].to_s)
  rescue JSON::ParserError
    log << [uri, row['category'], nil, nil, nil, 'SKIPPED: unreadable proposed_terms_json']
    puts "Row #{i + 1}/#{rows.count}: #{uri} -> SKIPPED (unreadable proposed_terms_json)"
    next
  end

  if proposed.empty?
    log << [uri, row['category'], nil, nil, nil, 'SKIPPED: no proposed terms']
    next
  end

  # Never post a term without a type; ArchivesSpace requires term_type and a
  # partially resolved record should not have reached tier 1 in the first place.
  if proposed.any? { |term| term['term'].to_s.empty? || term['term_type'].to_s.empty? }
    log << [uri, row['category'], nil, proposed.to_json, nil, 'SKIPPED: incomplete term']
    next
  end

  begin
    subject = with_retries(uri) { @client.get(uri).parsed }
    before = (subject['terms'] || []).map { |t| "#{t['term']} (#{t['term_type']})" }.join(' | ')

    # The proposal was computed from the export. If someone edited the subject since,
    # writing it would silently overwrite their work -- so write only when the live
    # terms are still exactly what the export saw. Skipped rows are picked up by the
    # next convergence pass, which classifies the record afresh.
    expected = row['current_terms'].to_s
    if expected.empty? || before != expected
      reason = expected.empty? ? 'no current_terms to verify against' : 'changed since the export'
      log << [uri, row['category'], before, nil, nil, "SKIPPED: #{reason}"]
      puts "Row #{i + 1}/#{rows.count}: #{uri} -> SKIPPED (#{reason})"
      next
    end

    # A case-only edit cannot be stored: ArchivesSpace matches the Term row
    # case-insensitively and reuses the existing one, so the write reports success but
    # changes nothing -- and leaves the derived title disagreeing with the term.
    # plan_merges.rb filters these out; this is the backstop.
    current_terms = (subject['terms'] || []).map { |t| { term: t['term'], term_type: t['term_type'] } }
    proposed_terms = proposed.map { |t| { term: t['term'], term_type: t['term_type'] } }
    if DuplicateDetector.case_only_change?(current_terms, proposed_terms)
      log << [uri, row['category'], before, nil, nil, 'SKIPPED: case-only change cannot be stored']
      puts "Row #{i + 1}/#{rows.count}: #{uri} -> SKIPPED (case-only)"
      next
    end

    subject['terms'] = proposed.map do |term|
      {
        'term' => term['term'],
        'term_type' => term['term_type'],
        'jsonmodel_type' => 'term',
        'vocabulary' => subject['vocabulary'] || '/vocabularies/1'
      }
    end

    established = row['established_uri'].to_s
    subject['authority_id'] = established if WRITE_AUTHORITY_ID && !established.empty?

    # Pass the hash, not subject.to_json: ArchivesSpace::Client#post already calls
    # to_json on the payload, so encoding it here sends a JSON *string* and the
    # server answers "undefined method `keys' for #<String>". Many older scripts in
    # this repo pass .to_json; the newer LAE ones pass the bare hash, which is right.
    post = with_retries(uri) { @client.post(uri, subject) }
    # ArchivesSpace can return HTTP 200 with an error body, so check both.
    ok = post.status_code == 200 && !post.body.to_s.downcase.include?('error')
    after = subject['terms'].map { |t| "#{t['term']} (#{t['term_type']})" }.join(' | ')

    log << [uri, row['category'], before, after, subject['authority_id'],
            ok ? 'updated' : "ERROR: #{post.body}"]
    puts "Row #{i + 1}/#{rows.count}: #{uri} -> #{ok ? 'updated' : "ERROR #{post.body.to_s[0, 120]}"}"
  rescue StandardError => e
    log << [uri, row['category'], nil, nil, nil, "EXCEPTION: #{e.class}: #{e.message}"]
    puts "Row #{i + 1}/#{rows.count}: #{uri} -> EXCEPTION #{e.class}: #{e.message}"
  end
  log.flush
end

log.close
puts "Log written to #{LOG_PATH}"
puts "Process ended: #{Time.now}"
