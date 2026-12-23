# frozen_string_literal: true

require_relative 'agent_writes'
require_relative 'agent_update'

$stdout.sync = true
opts = AgentWrites.options
rows = AgentWrites.read_csv(AgentWrites::CLASSIFIED)
rows = rows.select { |r| opts[:uris].include?(r['uri']) } if opts[:uris]
rows = rows.first(opts[:limit]) if opts[:limit]
AgentWrites.banner('apply_agent_updates', rows.size)

log = CSV.open(AgentWrites.log_path('apply_agent_updates'), 'w')
log << %w[uri changes before_heading after_heading status]
lock = Mutex.new
counts = Hash.new(0)
done = 0

def unchanged_since_export?(agent, row)
  name = AgentForms.authorized_name(agent)
  AgentForms.parts(name, agent['jsonmodel_type']) == JSON.parse(row['current_parts']) &&
    name['authority_id'].to_s.strip == row['authority_id'].to_s
end

AgentWrites.run_parallel(rows, opts[:threads]) do |client, row|
  changes = []
  status =
    if AgentWrites.held.include?(row['uri'])
      'SKIPPED: on hold list'
    elsif !(agent = AgentWrites.fetch(client, row['uri']))
      'SKIPPED: no longer exists'
    elsif !unchanged_since_export?(agent, row)
      'SKIPPED: changed since the export'
    else
      record, changes = AgentUpdate.build(agent, row)
      if record.nil?
        changes.empty? ? 'no change' : "SKIPPED: #{changes.join(', ')}"
      elsif !opts[:apply]
        'would update'
      else
        add_agent_maintenance_history(record, "#{AgentWrites::RUN_NOTE}: #{changes.join(', ')}")
        response = client.post(row['uri'], record)
        response.status_code == 200 ? 'updated' : "FAILED: #{AgentWrites.error_text(response)}"
      end
    end
  lock.synchronize do
    counts[status.split(':').first] += 1
    # bearer:disable ruby_lang_file_generation
    log << [row['uri'], changes.join(';'), row['current_heading'], row['final_heading'], status]
    log.flush
    done += 1
    puts "  #{done}/#{rows.size} #{Time.now.strftime('%H:%M')}" if (done % 1000).zero?
  end
end
log.close
counts.each { |k, n| puts "#{n}\t#{k}" }
puts "Process ended: #{Time.now}"
