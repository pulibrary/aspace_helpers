# frozen_string_literal: true

require_relative 'agent_writes'

$stdout.sync = true
INPUT = File.join(__dir__, 'entity_id_repair.csv')
opts = AgentWrites.options
rows = AgentWrites.read_csv(INPUT)
rows = rows.first(opts[:limit]) if opts[:limit]
AgentWrites.banner('repair_entity_ids', rows.size)

def ids(list) = Array(list).map { |e| e.slice('entity_identifier', 'identifier_type') }

log = CSV.open(AgentWrites.log_path('repair_entity_ids'), 'w')
log << %w[uri heading status]
lock = Mutex.new
counts = Hash.new(0)
AgentWrites.run_parallel(rows, opts[:threads]) do |client, row|
  wrong = JSON.parse(row['wrong'])
  correct = JSON.parse(row['correct'])
  agent = AgentWrites.fetch(client, row['uri'])
  status =
    if agent.nil? then 'SKIPPED: no longer exists'
    elsif ids(agent['agent_identifiers']) != ids(wrong) then 'SKIPPED: entity ids are not the ones this run wrote'
    elsif !opts[:apply] then 'would repair'
    else
      agent['agent_identifiers'] = correct.map { |e| e.merge('jsonmodel_type' => 'agent_identifier') }
      add_agent_maintenance_history(agent, "#{AgentWrites::RUN_NOTE}: entity ids from a rejected LC match removed")
      response = client.post(row['uri'], agent)
      response.status_code == 200 ? 'repaired' : "FAILED: #{AgentWrites.error_text(response)}"
    end
  lock.synchronize do
    counts[status.split(':').first] += 1
    # bearer:disable ruby_lang_file_generation
    log << [row['uri'], row['heading'], status]
  end
end
log.close
counts.each { |k, n| puts "#{n}\t#{k}" }
puts "Process ended: #{Time.now}"
