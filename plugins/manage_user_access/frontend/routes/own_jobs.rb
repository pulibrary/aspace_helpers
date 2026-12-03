ArchivesSpace::Application.routes.draw do
  [AppConfig[:frontend_proxy_prefix], AppConfig[:frontend_prefix]].uniq.each do |prefix|
    scope prefix do
      match('/jobs/:id/cancel_own' => 'own_jobs#cancel', :via => [:post])
    end
  end
end
