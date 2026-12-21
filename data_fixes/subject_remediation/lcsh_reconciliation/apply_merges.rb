# frozen_string_literal: true

# Stage 5a of the LCSH reconciliation: merge the duplicate subjects that
# normalization exposes. Run this BEFORE apply_terms.rb.
#
# A merge re-points every record linked to the candidates at the destination and then
# DELETES the candidates. That is irreversible, so:
#
#   * DRY_RUN is true by default -- it reports exactly what it would do and stops
#   * LCSH_ENVIRONMENT is checked by ASpaceConnection, which refuses a host that does
#     not match it
#   * LIMIT caps the run
#   * every group is re-verified against live data first (see #verify), because a
#     plan built from an export can go stale, and merging on a stale plan would
#     delete the wrong record
#
#   bundle exec ruby apply_merges.rb            # dry run
#   bundle exec ruby apply_merges.rb --apply    # actually merge
#
# The endpoint is POST /merge_requests/subject with merge_destination /
# merge_candidates, matching data_fixes/merge_top_containers.rb. Subjects are global,
# so unlike top containers there is no repo_id parameter.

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
INPUT_PATH = File.join(__dir__, 'merge_plan.csv')
# Timestamped so a later pass never overwrites an earlier pass's record.
LOG_PATH = File.join(__dir__, "apply_merges_log_#{Time.now.strftime('%Y%m%d_%H%M%S')}.csv")
LIMIT = nil # nil for all groups
# -------------------------------------------

DRY_RUN = !ARGV.include?('--apply')

abort "Missing #{INPUT_PATH}; run plan_merges.rb first." unless File.exist?(INPUT_PATH)

@client = ASpaceConnection.connect(ENVIRONMENT)

rows = CSV.parse(File.read(INPUT_PATH, encoding: 'bom|utf-8'), headers: true)
rows = rows.first(LIMIT) if LIMIT

puts "Process started: #{Time.now} (environment: #{ENVIRONMENT}, #{rows.count} groups)"
puts(DRY_RUN ? 'DRY RUN -- nothing will be merged. Pass --apply to carry it out.' : '*** APPLYING MERGES ***')

# The plan was built from an export, so a record may have been edited since. Before
# deleting anything, confirm every record still exists and that each candidate still
# holds exactly the terms the plan recorded for it. Anything else means the plan is
# stale for this group and we must not act on it.
#
# Returns nil when the group is safe, or a string describing the discrepancy.
#
# expected_forms is the plan's candidate_current_forms column:
#   "/subjects/123=Foo--Bar | /subjects/456=Foo -- Bar."
def verify(destination_uri, candidate_uris, expected_forms)
  expected = parse_expected_forms(expected_forms)
  return "#{destination_uri} no longer exists" unless fetch(destination_uri)

  candidate_uris.filter_map { |uri| candidate_problem(uri, expected[uri]) }.first
rescue StandardError => e
  "verification failed: #{e.class}: #{e.message}"
end

def parse_expected_forms(expected_forms)
  expected_forms.to_s.split(' | ').to_h do |pair|
    uri, form = pair.split('=', 2)
    [uri, form.to_s]
  end
end

def candidate_problem(uri, wanted)
  record = fetch(uri)
  return "#{uri} no longer exists" unless record

  actual = (record['terms'] || []).map { |t| t['term'] }.join('--')
  return nil if wanted.nil? || actual == wanted

  "#{uri} changed since the plan was built (now #{actual.inspect}, expected #{wanted.inspect})"
end

def fetch(uri)
  record = @client.get(uri).parsed
  record.is_a?(Hash) && record['uri'] ? record : nil
rescue StandardError
  nil
end

log = CSV.open(LOG_PATH, 'w')
log << %w[merge_destination merge_candidates group_size canonical_form status]

merged = 0
HELD = HoldList.uris
rows.each_with_index do |row, i|
  destination = row['merge_destination']
  candidates = row['merge_candidates'].to_s.split(/\s+/).reject(&:empty?)

  if ([destination] + candidates).any? { |u| HELD.include?(u) }
    log << [destination, candidates.join(' '), row['group_size'], row['canonical_form'], 'SKIPPED: on hold list']
    next
  end

  if candidates.empty?
    log << [destination, nil, row['group_size'], row['canonical_form'], 'SKIPPED: no candidates']
    next
  end

  label = "Group #{i + 1}/#{rows.count}: #{candidates.length} -> #{destination}"

  begin
    problem = verify(destination, candidates, row['candidate_current_forms'])
    if problem
      log << [destination, candidates.join(' '), row['group_size'], row['canonical_form'], "SKIPPED: #{problem}"]
      puts "#{label} -> SKIPPED (#{problem})"
      next
    end

    if DRY_RUN
      log << [destination, candidates.join(' '), row['group_size'], row['canonical_form'], 'DRY RUN: would merge']
      puts "#{label} -> would merge  [#{row['canonical_form']}]"
      next
    end

    post = @client.post('/merge_requests/subject', {
                          merge_destination: { ref: destination },
                          merge_candidates: candidates.map { |uri| { ref: uri } }
                        })
    ok = post.status_code == 200 && !post.body.to_s.downcase.include?('error')
    log << [destination, candidates.join(' '), row['group_size'], row['canonical_form'],
            ok ? 'merged' : "ERROR: #{post.body}"]
    merged += 1 if ok
    puts "#{label} -> #{ok ? 'merged' : "ERROR #{post.body.to_s[0, 160]}"}"
  rescue StandardError => e
    log << [destination, candidates.join(' '), row['group_size'], row['canonical_form'],
            "EXCEPTION: #{e.class}: #{e.message}"]
    puts "#{label} -> EXCEPTION #{e.class}: #{e.message}"
  end
  log.flush
end

log.close
puts
puts(DRY_RUN ? 'Dry run complete; nothing was changed.' : "Merged #{merged} group(s).")
puts "Log written to #{LOG_PATH}"
puts "Process ended: #{Time.now}"
