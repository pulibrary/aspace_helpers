require_relative '../../helper_methods.rb'
require 'json'

REPO = 9
out = ARGV[0] || File.join(__dir__, 'aspace_eng.json')
aspace_login

containers = {}
tc = @client.get("repositories/#{REPO}/top_containers/search", query: {q: '*'}).parsed
tc['response']['docs'].each do |d|
  j = JSON.parse(d['json'])
  containers[j['uri']] = [j['type'], j['indicator']].compact.join(' ')
end
warn "top containers: #{containers.size} (numFound #{tc['response']['numFound']})"

resources = []
@client.get("repositories/#{REPO}/resources", query: {all_ids: true}).parsed.sort.each do |rid|
  res = @client.get("repositories/#{REPO}/resources/#{rid}").parsed
  comps = []
  page = 1
  loop do
    s = @client.get("repositories/#{REPO}/search", query: {q: '*', type: ['archival_object'], filter_query: ["resource:\"#{res['uri']}\""], page: page, page_size: 250}).parsed
    s['results'].each do |h|
      j = JSON.parse(h['json'])
      comps << {
        uri: j['uri'], ref_id: j['ref_id'], component_id: j['component_id'], title: j['title'],
        level: j['level'], publish: j['publish'], position: j['position'], parent: j.dig('parent', 'ref'),
        dates: j['dates'].map { |d| d['expression'] || [d['begin'], d['end']].compact.join('-') },
        containers: j['instances'].map { |i| i.dig('sub_container', 'top_container', 'ref') }.compact.map { |r| containers[r] || r },
        digital_objects: j['instances'].map { |i| i.dig('digital_object', 'ref') }.compact
      }
    end
    break if page >= s['last_page'].to_i

    page += 1
    sleep 0.2
  end
  warn "#{res['ead_id']}: #{comps.size}"
  resources << {uri: res['uri'], ead_id: res['ead_id'], title: res['title'], components: comps}
  sleep 0.2
end

dos = {}
resources.flat_map { |r| r[:components] }.flat_map { |c| c[:digital_objects] }.uniq.each do |uri|
  d = @client.get(uri).parsed
  dos[uri] = {title: d['title'], digital_object_id: d['digital_object_id'], publish: d['publish'],
              file_versions: d['file_versions'].map { |f| f['file_uri'] }}
  sleep 0.2
end
warn "digital objects: #{dos.size}"

File.write(out, JSON.pretty_generate({pulled: Time.now.strftime('%Y-%m-%d'), resources: resources, digital_objects: dos}))
