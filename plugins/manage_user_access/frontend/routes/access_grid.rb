ArchivesSpace::Application.routes.draw do
  [AppConfig[:frontend_proxy_prefix], AppConfig[:frontend_prefix]].uniq.each do |prefix|
    scope prefix do
      match('/access_grid' => 'access_grid#index', :via => [:get])
      match('/access_grid/permissions' => 'access_grid#permissions', :via => [:get])
      match('/access_grid/:id' => 'access_grid#edit', :via => [:get])
      match('/access_grid/:id' => 'access_grid#update', :via => [:post])
    end
  end
end
