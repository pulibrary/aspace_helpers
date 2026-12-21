# frozen_string_literal: true

require 'archivesspace/client'
require 'active_support/all'
require 'csv'
require 'json'
require_relative '../../../helper_methods'
require_relative '../../subject_remediation/lcsh_reconciliation/aspace_connection'
require_relative '../../subject_remediation/lcsh_reconciliation/hold_list'
require_relative 'agent_forms'

module AgentWrites
  HOLD_LIST = File.join(__dir__, 'hold_list.csv')
  CLASSIFIED = File.join(__dir__, 'agents_classified.csv')
  MERGE_PLAN = File.join(__dir__, 'agent_merge_plan.csv')
  RUN_NOTE = 'Agent reconciliation 2026 (data_fixes/agents_remediation/lcnaf_reconciliation)'

  module_function

  def options
    @options ||= {
      apply: ARGV.include?('--apply'),
      limit: ARGV.find { |a| a.start_with?('--limit=') }&.split('=', 2)&.last&.to_i,
      threads: (ARGV.find { |a| a.start_with?('--threads=') }&.split('=', 2)&.last || 1).to_i,
      uris: ARGV.find { |a| a.start_with?('--uris=') }&.split('=', 2)&.last&.split(','),
      allow_collapse: ARGV.find { |a| a.start_with?('--allow-collapse=') }&.split('=', 2)&.last.to_s.split(',')
    }
  end

  def environment = ASpaceConnection.environment

  def client = ASpaceConnection.connect(environment)

  def held = @held ||= HoldList.uris(HOLD_LIST)

  def banner(name, count)
    puts "#{name} started #{Time.now} (environment: #{environment}, #{count} items)"
    puts(options[:apply] ? '*** APPLYING ***' : 'DRY RUN -- nothing will be written. Pass --apply to carry it out.')
  end

  def log_path(name)
    suffix = options[:apply] ? '' : '_DRYRUN'
    File.join(__dir__, "#{name}_log_#{Time.now.strftime('%Y%m%d_%H%M%S')}#{suffix}.csv")
  end

  def read_csv(path) = CSV.read(path, headers: true, encoding: 'bom|utf-8').map(&:to_h)

  def fetch(client, uri)
    attempts = 0
    begin
      response = client.get(uri)
      return nil if response.status_code == 404

      response.parsed
    rescue StandardError
      attempts += 1
      raise if attempts > 3

      sleep(attempts * 2)
      retry
    end
  end

  def linked_count(client, uri)
    client.get('/search', { query: { q: "agent_uris:\"#{uri}\"", page: 1, page_size: 1, fields: %w[uri] } })
          .parsed['total_hits'].to_i
  end

  def error_text(response)
    body = response.parsed
    body.is_a?(Hash) ? (body['error'] || body).to_json : response.body.to_s[0, 300]
  end

  def run_parallel(items, threads)
    queue = Queue.new
    items.each { |item| queue << item }
    Array.new([threads, 1].max) do
      Thread.new do
        worker_client = client
        while (item = begin
          queue.pop(true)
        rescue ThreadError
          nil
        end)
          yield(worker_client, item)
        end
      end
    end.each(&:join)
  end
end
