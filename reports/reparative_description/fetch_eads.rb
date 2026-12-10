require 'archivesspace/client'
require 'fileutils'
require 'json'
require_relative '../../helper_methods'
require_relative 'lexicon_search_config'

REPO = 5
EAD_DIR = ENV.fetch('EAD_DIR', File.expand_path('eads', __dir__))
FileUtils.mkdir_p(EAD_DIR)

aspace_login
(ARGV.empty? ? EADIDS : ARGV).each do |eadid|
  started = Time.now
  found = @client.get("/repositories/#{REPO}/find_by_id/resources",
                      query: { 'identifier[]' => [eadid].to_json }).parsed
  uri = found.dig('resources', 0, 'ref')
  unless uri
    warn "#{eadid}: no resource found in repo #{REPO}"
    next
  end
  id = uri.split('/').last
  response = @client.get("/repositories/#{REPO}/resource_descriptions/#{id}.xml",
                         query: { include_daos: true, include_unpublished: false, numbered_cs: false })
  unless response.status_code == 200
    warn "#{eadid}: export failed (#{response.status_code})"
    next
  end
  File.write(File.join(EAD_DIR, "#{eadid}.EAD.xml"), response.body)
  puts "#{eadid} #{uri} #{(Time.now - started).round(1)}s"
end
