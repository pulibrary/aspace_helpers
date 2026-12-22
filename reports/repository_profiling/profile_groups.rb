require 'csv'
require 'json'
require_relative '../../helper_methods'

OUT_DIR = ENV.fetch('OUT_DIR', __dir__)
SAMPLE = ENV.fetch('SAMPLE', '40').to_i
MIN_GROUP = 3
RNG = Random.new(42)

def search_all(repo_uri, query)
  seen = Set.new
  page = 1
  loop do
    res = @client.get("#{repo_uri}/search", query: query.merge(page: page, page_size: 250)).parsed
    fresh = (res['results'] || []).reject { |d| seen.include?(d['uri']) }
    break if fresh.empty?

    fresh.each do |d|
      seen << d['uri']
      yield JSON.parse(d['json'])
    end
    break if page >= res['last_page'].to_i

    page += 1
  end
end

def shape(value)
  v = value.to_s.strip
  return 'blank' if v.empty?

  case v
  when /\A\d+\z/ then 'digits'
  when /\A\d+[a-z]\z/i then 'digits+letter'
  when /\A\d+\s*-\s*\d+\z/ then 'digit range'
  when /\A[a-z]+\s*-?\s*\d+\z/i then 'prefix+digits'
  when /\A\d+(\.\d+)+\z/ then 'dotted'
  else 'other'
  end
end

def date_shape(expr)
  e = expr.to_s.strip
  return 'none' if e.empty?

  case e
  when /\Aundated\z/i then 'undated'
  when /\A\d{4}\z/ then 'YYYY'
  when /\A\d{4}\s*-\s*\d{4}\z/ then 'YYYY-YYYY'
  when /\A(circa|ca\.?|approximately)/i then 'circa'
  when /\A\d{4}s\z/, /\A\d{4}s\s*-\s*\d{4}s\z/ then 'decade'
  when /\A\d{4}\s+\w+(\s+\d{1,2})?\z/ then 'YYYY Month (D)'
  when /\A\w+\s+\d{1,2},?\s+\d{4}\z/, /\A\w+\s+\d{4}\z/ then 'Month (D,) YYYY'
  when /\A\d{4}-\d{2}(-\d{2})?\z/ then 'ISO'
  when /\d{4}.*(,|and|;).*\d{4}/ then 'list/bulk'
  else 'other'
  end
end

def group_key(repo_code, json)
  prefix = json['id_0'].to_s[/\A[A-Za-z]+/].to_s.upcase
  prefix = 'NONE' if prefix.empty?
  "#{repo_code}:#{prefix}"
end

class Tally
  attr_reader :n

  def initialize
    @n = 0
    @counts = Hash.new { |h, k| h[k] = Hash.new(0) }
    @flags = Hash.new(0)
    @nums = Hash.new { |h, k| h[k] = [] }
  end

  def record
    @n += 1
  end

  def flag(name, bool)
    @flags[name] += 1 if bool
  end

  def count(dim, val, by = 1)
    @counts[dim][val.to_s] += by
  end

  def num(name, value)
    @nums[name] << value
  end

  def rows(scope, group)
    out = @flags.map { |k, v| [group, scope, 'pct', k, '', (100.0 * v / @n).round(1), v] }
    @counts.each do |dim, h|
      total = h.values.sum
      h.sort_by { |_, v| -v }.each { |val, v| out << [group, scope, 'dist', dim, val, (100.0 * v / total).round(1), v] }
    end
    @nums.each do |k, arr|
      s = arr.sort
      out << [group, scope, 'median', k, '', s[s.size / 2], s.size]
      out << [group, scope, 'max', k, '', s.last, s.size]
    end
    out
  end
end

def profile_notes(tally, notes)
  types = (notes || []).map { |n| n['type'] }.uniq
  types.each { |ty| tally.count('note type (share of note occurrences)', ty) }
  (notes || []).each { |n| tally.count('note model', "#{n['type']}:#{n['jsonmodel_type'].sub('note_', '')}") if %w[scopecontent accessrestrict physloc processinfo].include?(n['type']) }
  types
end

def profile_dates(tally, dates)
  tally.flag('has date', dates.any?)
  dates.each do |d|
    tally.count('date shape', date_shape(d['expression']))
    tally.count('date type', d['date_type'])
    tally.count('date label', d['label'])
    structured = d['expression'].to_s.empty? ? 'normalized only' : 'both'
    structured = 'expression only' if d['begin'].to_s.empty?
    tally.count('date structured?', structured)
  end
end

aspace_login
warn "Logged in as #{ENV.fetch('ASPACE_USER', nil)} at #{ENV.fetch('ASPACE_URL', nil)}"

repos = @client.get('repositories').parsed
resources = Hash.new { |h, k| h[k] = [] }
res_tally = Hash.new { |h, k| h[k] = Tally.new }

repos.each do |repo|
  search_all(repo['uri'], { 'type[]' => 'resource' }) do |j|
    resources[[repo, group_key(repo['repo_code'], j)]] << j
  end
end

merged = Hash.new { |h, k| h[k] = [] }
resources.each do |(repo, key), list|
  key = "#{repo['repo_code']}:other" if list.size < MIN_GROUP
  merged[[repo, key]].concat(list)
end

merged.each do |(_repo, key), list|
  list.each do |j|
    t = res_tally[key]
    t.record
    t.count('level', j['level'])
    t.count('finding aid status', j['finding_aid_status'])
    t.count('description rules', j['finding_aid_description_rules'])
    t.flag('published', j['publish'])
    t.flag('has resource-level instances', (j['instances'] || []).any?)
    t.flag('has agents', (j['linked_agents'] || []).any?)
    t.flag('has subjects', (j['subjects'] || []).any?)
    (j['extents'] || []).each do |e|
      t.count('extent type', e['extent_type'])
      t.count('extent portion', e['portion'])
    end
    profile_dates(t, j['dates'] || [])
    types = profile_notes(t, j['notes'])
    %w[accessrestrict userestrict scopecontent bioghist arrangement processinfo acqinfo custodhist physloc altformavail otherfindaid prefercite].each do |ty|
      t.flag("note: #{ty}", types.include?(ty))
    end
  end
end

ao_tally = Hash.new { |h, k| h[k] = Tally.new }
sampled = []

merged.each do |(repo, key), list|
  picks = list.size <= SAMPLE ? list : list.shuffle(random: RNG).first(SAMPLE)
  picks.each do |res|
    tc = {}
    tcs = @client.get("#{repo['uri']}/top_containers/search", query: { q: "collection_uri_u_sstr:\"#{res['uri']}\"" }).parsed
    (tcs.dig('response', 'docs') || []).each do |d|
      tj = JSON.parse(d['json'])
      tc[tj['uri']] = tj
    end

    t = ao_tally[key]
    n_ao = 0
    max_depth = 0
    search_all(repo['uri'], { 'type[]' => 'archival_object', q: "resource:\"#{res['uri']}\"" }) do |a|
      n_ao += 1
      t.record
      depth = (a['ancestors'] || []).size
      max_depth = depth if depth > max_depth
      t.count('depth', depth)
      t.count('level', a['level'] == 'otherlevel' ? "otherlevel:#{a['other_level']}" : a['level'])
      t.flag('published', a['publish'])
      t.flag('has component_id', !a['component_id'].to_s.empty?)
      t.flag('no title (date-only)', a['title'].to_s.strip.empty?)
      t.flag('box/folder number in title', a['title'].to_s =~ /\b(box|folder|reel|item)\s*#?\d/i)
      t.flag('has extent', (a['extents'] || []).any?)
      t.flag('has agents', (a['linked_agents'] || []).any?)
      t.flag('has subjects', (a['subjects'] || []).any?)
      t.flag('has rights restriction', (a['notes'] || []).any? { |n| n['rights_restriction'] })
      profile_dates(t, a['dates'] || [])
      types = profile_notes(t, a['notes'])
      %w[accessrestrict scopecontent physloc processinfo altformavail materialspec odd physdesc].each do |ty|
        t.flag("note: #{ty}", types.include?(ty))
      end
      insts = a['instances'] || []
      t.flag('has any instance', insts.any?)
      t.flag('has digital object', insts.any? { |i| i['instance_type'] == 'digital_object' })
      t.flag('has container instance', insts.any? { |i| i['sub_container'] })
      t.flag('multiple container instances', insts.count { |i| i['sub_container'] } > 1)
      insts.each do |i|
        t.count('instance type', i['instance_type'])
        sc = i['sub_container'] or next
        top = tc[sc.dig('top_container', 'ref')]
        t.count('top container type', top ? top['type'] : '(not found)')
        t.count('top container indicator shape', top ? shape(top['indicator']) : '(not found)')
        t.count('top container has barcode', top ? !top['barcode'].to_s.empty? : '(not found)')
        t.count('child container type', sc['type_2'].to_s.empty? ? '(none)' : sc['type_2'])
        t.count('child indicator shape', shape(sc['indicator_2'])) unless sc['type_2'].to_s.empty?
        t.count('grandchild container type', sc['type_3']) unless sc['type_3'].to_s.empty?
      end
    end
    t.num('components per resource', n_ao)
    t.num('max depth per resource', max_depth)
    sampled << [key, res['uri'], res['id_0'], n_ao]
    warn "#{key} #{res['id_0']}: #{n_ao}"
  end
end

header = %w[group scope stat metric value percent count]
CSV.open(File.join(OUT_DIR, 'profile_long.csv'), 'w') do |csv|
  csv << header
  res_tally.sort.each { |g, t| t.rows('resource', g).each { |r| csv << r } }
  ao_tally.sort.each { |g, t| t.rows('component', g).each { |r| csv << r } }
end
CSV.open(File.join(OUT_DIR, 'profile_groups.csv'), 'w') do |csv|
  csv << %w[group resources components_sampled]
  res_tally.sort.each { |g, t| csv << [g, t.n, ao_tally[g].n] }
end
CSV.open(File.join(OUT_DIR, 'profile_sampled_resources.csv'), 'w') do |csv|
  csv << %w[group resource_uri id_0 components]
  sampled.each { |r| csv << r }
end
warn 'done'
