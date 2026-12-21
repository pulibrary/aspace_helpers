# frozen_string_literal: true

# Converts should_be_agent subjects into agent records, in three phases:
#
#   1. create the agent (or adopt the existing one the plan identified)
#   2. re-point every linked record: drop the subject link, add a linked_agents entry
#      with role "subject", carrying the heading's subdivisions as terms
#   3. delete the now-unreferenced subject
#
# Phases 1 and 2 run together. Phase 3 is gated SEPARATELY behind --delete, because it
# is the irreversible half and there is no reason to do it in the same breath as the
# re-pointing -- run it once you are satisfied the links moved.
#
#   bundle exec ruby apply_agent_conversion.rb              # dry run, changes nothing
#   bundle exec ruby apply_agent_conversion.rb --apply      # create agents, move links
#   bundle exec ruby apply_agent_conversion.rb --apply --delete   # ...and delete subjects
#
# A subject is only ever deleted after its links have been confirmed moved: phase 3
# re-checks that nothing still references it, so a partial phase 2 cannot strand data.

require 'archivesspace/client'
require 'active_support/all'
require 'json'
require 'csv'
require_relative '../../../helper_methods.rb'
require_relative 'agent_builder'
require_relative 'aspace_connection'
require_relative 'hold_list'

# ---- Configuration ----
ENVIRONMENT = ASpaceConnection.environment # set LCSH_ENVIRONMENT=staging|production
PLAN_PATH = File.join(__dir__, 'agent_conversion_plan.csv')
# Timestamped so a later pass never overwrites an earlier pass's record.
LOG_PATH = File.join(__dir__, "apply_agent_conversion_log_#{Time.now.strftime('%Y%m%d_%H%M%S')}.csv")
LIMIT = nil # nil for all rows
MAX_RETRIES = 3
# -----------------------

DRY_RUN = !ARGV.include?('--apply')
DELETE_SUBJECTS = ARGV.include?('--delete')

abort "Missing #{PLAN_PATH}; run plan_agent_conversion.rb first." unless File.exist?(PLAN_PATH)

@client = ASpaceConnection.connect(ENVIRONMENT)
rows = CSV.parse(File.read(PLAN_PATH, encoding: 'bom|utf-8'), headers: true)
rows = rows.first(LIMIT) if LIMIT

puts "Process started: #{Time.now} (#{rows.count} subjects)"
puts(DRY_RUN ? 'DRY RUN -- nothing will be changed. Pass --apply to carry it out.' : '*** APPLYING ***')
puts(DELETE_SUBJECTS ? 'Subjects WILL be deleted once their links are confirmed moved.' : 'Subjects will be kept (pass --delete to remove them).')

def with_retries(label)
  attempts = 0
  begin
    yield
  rescue StandardError => e
    attempts += 1
    raise e if attempts > MAX_RETRIES

    warn "  retry #{attempts}/#{MAX_RETRIES} for #{label} after #{e.class}"
    sleep(attempts * 2)
    retry
  end
end

# Is anything still pointing at this subject? Checked against the RECORDS, not the
# search index. ArchivesSpace reindexes asynchronously, and right after a re-pointing
# run the index still named 61 subjects as linked when the records themselves were
# already clear -- a guard reading the index would refuse to delete perfectly finished
# work. The index is still consulted, but only to widen the set of records to verify,
# so a link created since the plan was built is not missed.
def blocking_record(subject_uri, known_records)
  (known_records | indexed_records(subject_uri)).uniq.find do |uri|
    record = @client.get(uri).parsed
    record.is_a?(Hash) && record['uri'] &&
      (record['subjects'] || []).any? { |s| s['ref'] == subject_uri }
  end
end

def indexed_records(subject_uri)
  index = @client.get('/search', { query: { q: "subject_uris:\"#{subject_uri}\"",
                                            page: 1, page_size: 100 } }).parsed
  (index['results'] || []).map { |doc| doc['id'] }
rescue StandardError => e
  warn "  index check failed for #{subject_uri}: #{e.class}"
  []
end

def ok?(post)
  post.status_code == 200 && !post.body.to_s.downcase.include?('error')
end

log = CSV.open(LOG_PATH, 'w')
log << %w[subject_uri name action agent_uri record status detail]

created = 0
repointed = 0
deleted = 0

# Several subjects can share one name -- "Jesuits" appears three times -- so an agent
# created for the first must be reused by the rest rather than created again. Keyed by
# the plan's name so it survives within a run; across runs the uniqueness error below
# recovers the same way.
agents_by_name = {}

# ArchivesSpace answers a duplicate with the URI of the record it clashed with, which
# is exactly the agent we should have used.
def conflicting_agent(body)
  JSON.parse(body.to_s).dig('error', 'conflicting_record')&.first
rescue JSON::ParserError
  nil
end

HELD = HoldList.uris
rows.each_with_index do |row, i|
  subject_uri = row['subject_uri']
  if HELD.include?(subject_uri)
    log << [subject_uri, row['name'], row['action'], nil, nil, 'SKIPPED', 'on hold list']
    next
  end
  name = row['name']
  action = row['action']
  label = "#{i + 1}/#{rows.count} #{name.to_s[0, 40]}"

  if action == 'SKIP'
    log << [subject_uri, name, action, nil, nil, 'SKIPPED', row['notes']]
    next
  end

  begin
    # --- phase 1: the agent ---
    agent_uri = row['existing_agent_uri']
    agent_uri = agents_by_name[name] if agent_uri.to_s.empty? && agents_by_name.key?(name)

    if agent_uri.to_s.empty?
      agent = JSON.parse(row['agent_json'].to_s)
      endpoint = AgentBuilder.endpoint_for(row['agent_type'])
      if DRY_RUN
        agent_uri = "(would create #{row['agent_type']})"
      else
        post = with_retries(name) { @client.post(endpoint, agent) }
        parsed = post.parsed
        if parsed.is_a?(Hash) && parsed['uri']
          agent_uri = parsed['uri']
          created += 1
        elsif (existing_uri = conflicting_agent(post.body))
          # Already there -- from an earlier run, or from a sibling subject sharing
          # this name. Adopt it rather than fail the row.
          agent_uri = existing_uri
          log << [subject_uri, name, action, agent_uri, nil, 'agent already existed', 'adopted conflicting record']
        else
          log << [subject_uri, name, action, nil, nil, 'ERROR: agent not created', post.body.to_s[0, 200]]
          puts "#{label} -> ERROR creating agent"
          next
        end
        agents_by_name[name] = agent_uri
      end
    end
    log << [subject_uri, name, action, agent_uri, nil, DRY_RUN ? 'DRY RUN: agent' : 'agent ready', row['agent_type']]

    # --- phase 2: move the links ---
    subdivisions = JSON.parse(row['subdivisions_json'].to_s).map do |term|
      { 'term' => term['term'], 'term_type' => term['term_type'],
        'jsonmodel_type' => 'term', 'vocabulary' => '/vocabularies/1' }
    end
    terms = subdivisions.reject { |t| t['term'].to_s.empty? || t['term_type'].to_s.empty? }

    row['linked_records'].to_s.split(/\s+/).reject(&:empty?).each do |record_uri|
      record = with_retries(record_uri) { @client.get(record_uri).parsed }
      unless record.is_a?(Hash) && record['uri']
        log << [subject_uri, name, action, agent_uri, record_uri, 'SKIPPED', 'record not found']
        next
      end

      before = (record['subjects'] || []).map { |s| s['ref'] }
      unless before.include?(subject_uri)
        log << [subject_uri, name, action, agent_uri, record_uri, 'SKIPPED', 'no longer references the subject']
        next
      end

      record['subjects'] = (record['subjects'] || []).reject { |s| s['ref'] == subject_uri }
      record['linked_agents'] ||= []
      # "Already linked" means the same agent, role AND terms. Matching on agent and
      # role alone silently dropped the subject's subdivisions on 15 links on
      # 2026-10-09 (e.g. a record already linking United States. Army with
      # History--Sources lost Officers--19th century--Sources).
      wanted = terms.map { |t| [t['term'], t['term_type']] }
      already = record['linked_agents'].any? do |a|
        a['ref'] == agent_uri && a['role'] == 'subject' &&
          (a['terms'] || []).map { |t| [t['term'], t['term_type']] } == wanted
      end
      unless already
        entry = { 'ref' => agent_uri, 'role' => 'subject' }
        entry['terms'] = terms if terms.any?
        record['linked_agents'] << entry
      end

      if DRY_RUN
        log << [subject_uri, name, action, agent_uri, record_uri, 'DRY RUN: would re-point',
                "terms: #{terms.map { |t| t['term'] }.join(', ')}"]
        next
      end

      post = with_retries(record_uri) { @client.post(record_uri, record) }
      if ok?(post)
        repointed += 1
        log << [subject_uri, name, action, agent_uri, record_uri, 're-pointed',
                "terms: #{terms.map { |t| t['term'] }.join(', ')}"]
      else
        log << [subject_uri, name, action, agent_uri, record_uri, 'ERROR', post.body.to_s[0, 200]]
      end
    end

    # --- phase 3: delete the subject, only once nothing references it ---
    if DELETE_SUBJECTS && !DRY_RUN
      blocker = blocking_record(subject_uri, row['linked_records'].to_s.split(/\s+/).reject(&:empty?))
      if blocker
        log << [subject_uri, name, action, agent_uri, blocker, 'KEPT', 'still referenced by this record']
      else
        del = with_retries(subject_uri) { @client.delete(subject_uri) }
        if ok?(del)
          deleted += 1
          log << [subject_uri, name, action, agent_uri, nil, 'subject deleted', nil]
        else
          log << [subject_uri, name, action, agent_uri, nil, 'ERROR: delete failed', del.body.to_s[0, 200]]
        end
      end
    end

    puts "#{label} -> #{action} #{agent_uri}"
  rescue StandardError => e
    log << [subject_uri, name, action, nil, nil, "EXCEPTION: #{e.class}", e.message[0, 200]]
    puts "#{label} -> EXCEPTION #{e.class}: #{e.message[0, 120]}"
  end
  log.flush
end

log.close
puts
if DRY_RUN
  puts 'Dry run complete; nothing was changed.'
else
  puts "Agents created: #{created}   links re-pointed: #{repointed}   subjects deleted: #{deleted}"
end
puts "Log written to #{LOG_PATH}"
puts "Process ended: #{Time.now}"
