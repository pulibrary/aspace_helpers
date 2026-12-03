# Each feature has its own routes, controller, views and locale file.
require_relative 'lib/access_grid'

%w[access_grid own_jobs].each do |feature|
  ArchivesSpace::Application.extend_aspace_routes(File.join(File.dirname(__FILE__), "routes", "#{feature}.rb"))
end
