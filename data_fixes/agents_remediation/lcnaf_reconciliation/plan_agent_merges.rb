# frozen_string_literal: true

require 'archivesspace/client'
require 'active_support/all'
require 'csv'
require 'json'
require_relative '../../../helper_methods'
require_relative '../../subject_remediation/lcsh_reconciliation/aspace_connection'
require_relative 'agent_forms'

$stdout.sync = true
ENVIRONMENT = ASpaceConnection.environment
INPUT = ARGV.first || File.join(__dir__, 'agents_classified.csv')
OUTPUT = File.join(__dir__, 'agent_merge_plan.csv')
LINK_PAGE_SIZE = 250
MAX_LINK_PAGES = 8
EXCLUDED = %w[princeton_subject_like subject_subdivision_in_name].freeze

class UnionFind
  def initialize = @parent = {}
  def find(x) = (@parent[x] ||= x) == x ? x : (@parent[x] = find(@parent[x]))
  def union(a, b) = @parent[find(a)] = find(b)
end

def name_key(row)
  dates = AgentForms.years("#{row['final_heading']} #{row['existence_dates']}").uniq.sort.join('-')
  "#{row['type']}|#{AgentForms.word_key(row['final_heading'].to_s.gsub(AgentForms::YEAR, ''))}|#{dates}"
end

def undated_key(row)
  "#{row['type']}|#{AgentForms.word_key(row['final_heading'].to_s.gsub(AgentForms::YEAR, ''))}"
end

def first_word(row) = AgentForms.word_key(row['final_heading'].to_s.split(/[,.]/).first)

rows = CSV.read(INPUT, headers: true, encoding: 'bom|utf-8').map(&:to_h)
candidates = rows.reject { |r| r['held'] == 'true' || (r['categories'].to_s.split(';') & EXCLUDED).any? }
by_uri = candidates.to_h { |r| [r['uri'], r] }

uf = UnionFind.new
auth_linked = Set.new
candidates.group_by { |r| r['final_authority_id'] }.each do |aid, members|
  next if aid.to_s.empty? || members.size < 2

  members.each_cons(2) { |a, b| uf.union(a['uri'], b['uri']) }
  members.each { |m| auth_linked << m['uri'] }
end
identity_key = lambda do |row|
  return "lc:#{LcNames.lccn(row['lc_uri'])}" if %w[lc_id viaf_wikidata].include?(row['route']) && !row['lc_uri'].to_s.empty?

  aid = row['authority_id'].to_s
  if aid.match?(/viaf/i)
    (id = ViafLookup.viaf_id(aid)) && "viaf:#{id}"
  else
    (lccn = LcNames.lccn(aid)) && "lc:#{lccn}"
  end
end
candidates.group_by { |r| identity_key.call(r) }.each do |key, members|
  next if key.nil? || members.size < 2

  members.each_cons(2) { |a, b| uf.union(a['uri'], b['uri']) }
  members.each { |m| auth_linked << m['uri'] }
end
candidates.group_by { |r| name_key(r) }.each_value do |members|
  members.each_cons(2) { |a, b| uf.union(a['uri'], b['uri']) } if members.size > 1
end

groups = candidates.group_by { |r| uf.find(r['uri']) }.values.select { |g| g.size > 1 }
grouped = groups.flatten.to_set { |r| r['uri'] }
date_groups = candidates.group_by { |r| undated_key(r) }.values.select do |members|
  members.size > 1 && members.map { |m| grouped.include?(m['uri']) ? uf.find(m['uri']) : m['uri'] }.uniq.size > 1
end

@client = ASpaceConnection.connect(ENVIRONMENT)

def linked_records(uri)
  records = []
  total = nil
  (1..MAX_LINK_PAGES).each do |page|
    result = @client.get('/search', { query: { q: "agent_uris:\"#{uri}\"", page: page, page_size: LINK_PAGE_SIZE,
                                              fields: %w[uri] } }).parsed
    total ||= result['total_hits'].to_i
    records.concat(result['results'].map { |d| d['uri'] })
    break if page >= result['last_page'].to_i
  end
  [total.to_i, records]
end

to_count = (groups.flatten + date_groups.flatten).map { |r| r['uri'] }.uniq
puts "#{groups.size} merge groups, #{date_groups.size} date-only groups; counting links for #{to_count.size} agents"
links = {}
to_count.each_with_index do |uri, i|
  links[uri] = linked_records(uri)
  puts "  #{i + 1}/#{to_count.size}" if ((i + 1) % 200).zero?
end

def authority_rank(row)
  aid = row['final_authority_id'].to_s
  return 0 if aid.include?('id.loc.gov')
  return 1 if aid.include?('viaf.org')

  2
end

def survivor(members, links)
  members.min_by { |m| [authority_rank(m), -links[m['uri']][0], m['create_time'].to_s] }
end

def shared_records(members, links)
  members.flat_map { |m| links[m['uri']][1].uniq }.tally.count { |_, n| n > 1 }
end

plan = []
groups.each_with_index do |members, i|
  reasons = []
  reasons << 'different_types' if members.map { |m| m['type'] }.uniq.size > 1
  shared_original = members.filter_map { |m| identity_key.call(m) }.uniq.size == 1 &&
                    members.all? { |m| identity_key.call(m) }
  if members.filter_map { |m| m['final_authority_id'].presence }.uniq.size > 1 && !shared_original
    reasons << 'different_authority_ids'
  end
  if members.all? { |m| auth_linked.include?(m['uri']) } && members.map { |m| first_word(m) }.uniq.size > 1
    reasons << 'names_disagree'
  end
  shared = shared_records(members, links)
  reasons << 'records_link_several_members' if shared.positive?
  mode = (reasons - ['records_link_several_members']).empty? ? 'auto' : 'review'
  keep = survivor(members, links)
  members.each do |m|
    plan << { 'group' => "G#{i + 1}", 'mode' => mode, 'reasons' => reasons.join(';'),
              'action' => m.equal?(keep) ? 'keep' : 'merge_into_survivor', 'survivor' => keep['uri'],
              'uri' => m['uri'], 'type' => m['type'], 'current_heading' => m['current_heading'],
              'final_heading' => m['final_heading'], 'final_authority_id' => m['final_authority_id'],
              'existence_dates' => m['existence_dates'], 'linked_records' => links[m['uri']][0],
              'shared_records_in_group' => shared, 'roles' => m['roles'] }
  end
end
date_groups.each_with_index do |members, i|
  keep = survivor(members, links)
  members.each do |m|
    plan << { 'group' => "D#{i + 1}", 'mode' => 'review', 'reasons' => 'dates_differ',
              'action' => m.equal?(keep) ? 'keep' : 'merge_into_survivor', 'survivor' => keep['uri'],
              'uri' => m['uri'], 'type' => m['type'], 'current_heading' => m['current_heading'],
              'final_heading' => m['final_heading'], 'final_authority_id' => m['final_authority_id'],
              'existence_dates' => m['existence_dates'], 'linked_records' => links[m['uri']][0],
              'shared_records_in_group' => shared_records(members, links), 'roles' => m['roles'] }
  end
end

CSV.open(OUTPUT, 'w', write_headers: true, headers: plan.first&.keys || %w[group]) { |csv| plan.each { |r| csv << r.values } }
summary = plan.group_by { |r| r['group'] }.values.map(&:first).group_by { |r| [r['mode'], r['reasons']] }
puts "\nmerge groups by mode and reason:"
summary.sort_by { |_, v| -v.size }.each do |(mode, reasons), v|
  puts format('  %-7s %-55s %5d groups', mode, reasons.to_s.empty? ? '-' : reasons, v.size)
end
puts "agents that would be merged away automatically: #{plan.count { |r| r['mode'] == 'auto' && r['action'] != 'keep' }}"
puts "-> #{OUTPUT}"
