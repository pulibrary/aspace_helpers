# frozen_string_literal: true

# Makes an authority-file Record ID the primary one, so the agent browse columns
# (Source, Authority ID) show the authority instead of our local id.
#
# Decided 2026-12-03, reversing the 2026-10-14 scheme in PLAN.md (local NjP-<type>-<id>
# always primary). The staff Browse -> Agents "Source" and "Authority ID" columns read
# the *primary* agent_record_identifier, so every authority-linked agent showed "local".
#
# Rule, per agent:
#   1. an lcnaf Record ID exists  -> it becomes primary
#   2. else a viaf Record ID      -> it becomes primary
#   3. else                       -> unchanged (local stays primary)
# Nothing is added or removed; the local NjP id stays as a secondary Record ID.
#
# Skipped for review (logged, not written):
#   - more than one Record ID from the winning source
#   - the authorized name's authority_id points to a different id from the same source
#
# Candidates come from the search index (fast); each one is re-read from the record
# endpoint immediately before writing, and the rule is re-applied to that fresh copy.
#
#   LCSH_ENVIRONMENT=staging    bundle exec ruby promote_authority_record_ids.rb [--limit=N] [--uris=a,b]
#   LCSH_ENVIRONMENT=production bundle exec ruby promote_authority_record_ids.rb --apply --threads=4

require_relative 'agent_writes'

module PromoteAuthorityRecordIds
  ORDER = %w[lcnaf viaf].freeze
  TYPES = %w[agent_person agent_corporate_entity agent_family agent_software].freeze
  LOG_HEADERS = %w[uri title status old_primary new_primary detail].freeze

  module_function

  # Returns [status, new_identifiers_or_nil, old_primary, new_primary, detail]
  def plan(agent)
    ids = Array(agent['agent_record_identifiers'])
    old = ids.find { |r| r['primary_identifier'] }
    old_label = old && "#{old['source']}:#{old['record_identifier']}"
    source = ORDER.find { |s| ids.any? { |r| r['source'] == s } }
    return ['no_authority_id', nil, old_label, old_label, ''] unless source

    winners = ids.select { |r| r['source'] == source }
    if winners.size > 1
      return ['review_several_ids', nil, old_label, nil,
              "#{source}: #{winners.map { |r| r['record_identifier'] }.join(' ')}"]
    end

    winner = winners.first
    conflict = name_conflict(agent, source, winner['record_identifier'])
    return ['review_name_conflict', nil, old_label, nil, conflict] if conflict

    new_label = "#{source}:#{winner['record_identifier']}"
    return ['already_primary', nil, old_label, new_label, ''] if winner['primary_identifier'] && ids.count { |r| r['primary_identifier'] } == 1

    updated = ids.map { |r| r.merge('primary_identifier' => r.equal?(winner)) }
    updated = [updated.find { |r| r['primary_identifier'] }] + updated.reject { |r| r['primary_identifier'] }
    ['change', updated, old_label, new_label, '']
  end

  # The authorized name's authority_id, if it is from the same source, must name the same id.
  def name_conflict(agent, source, id)
    name = Array(agent['names']).find { |n| n['authorized'] } || {}
    return nil unless name['source'] == source && !name['authority_id'].to_s.empty?
    return nil if name['authority_id'].to_s.sub(%r{/\z}, '').split('/').last == id

    "authorized name #{source} authority_id #{name['authority_id']} vs Record ID #{id}"
  end

  def candidate_uris(client)
    uris = []
    page = 1
    loop do
      r = client.get('/search', { query: { q: '*:*', type: TYPES, page: page, page_size: 250 } }).parsed
      r['results'].each do |doc|
        ids = Array(JSON.parse(doc['json'])['agent_record_identifiers'])
        uris << doc['uri'] if ids.any? { |i| ORDER.include?(i['source']) && !i['primary_identifier'] }
      end
      break if page >= r['last_page'].to_i

      page += 1
    end
    uris.uniq
  end

  def process(client, uri, apply)
    agent = AgentWrites.fetch(client, uri)
    return [uri, '', 'not_found', nil, nil, ''] unless agent
    return [uri, agent['title'], 'held', nil, nil, ''] if AgentWrites.held.include?(uri)

    status, updated, old_label, new_label, detail = plan(agent)
    return [uri, agent['title'], status, old_label, new_label, detail] unless status == 'change'
    return [uri, agent['title'], 'would_change', old_label, new_label, ''] unless apply

    agent['agent_record_identifiers'] = updated
    response = client.post(uri, agent)
    if response.status_code == 200
      [uri, agent['title'], 'changed', old_label, new_label, '']
    else
      [uri, agent['title'], 'error', old_label, new_label, AgentWrites.error_text(response)]
    end
  rescue StandardError => e
    [uri, agent&.dig('title').to_s, 'error', nil, nil, "#{e.class}: #{e.message[0, 200]}"]
  end

  def run
    opts = AgentWrites.options
    client = AgentWrites.client
    uris = opts[:uris] || candidate_uris(client)
    uris = uris.first(opts[:limit]) if opts[:limit]
    AgentWrites.banner('promote_authority_record_ids', uris.size)

    path = AgentWrites.log_path('promote_authority_record_ids')
    lock = Mutex.new
    tally = Hash.new(0)
    done = 0
    CSV.open(path, 'w') do |csv|
      csv << LOG_HEADERS
      AgentWrites.run_parallel(uris, opts[:threads]) do |worker, uri|
        row = process(worker, uri, opts[:apply])
        lock.synchronize do
          csv << row
          csv.flush
          tally[row[2]] += 1
          done += 1
          puts "#{done}/#{uris.size} #{tally.sort.to_h}" if (done % 500).zero?
        end
      end
    end
    puts "Finished #{Time.now}: #{tally.sort.to_h}"
    puts "Log: #{path}"
  end
end

PromoteAuthorityRecordIds.run if $PROGRAM_NAME == __FILE__
