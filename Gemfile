source "https://gem.coop"

gem 'activesupport'
gem 'archivesspace-client', github: 'lyrasis/archivesspace-client'
gem "bcrypt_pbkdf"
gem 'csv'
gem "ed25519"
gem 'net-sftp'
gem 'net-ssh'
gem 'nokogiri', ">= 1.19.4"
gem 'rake'

group :development do
  gem "capistrano", "~> 3.20.1"
  gem "capistrano-bundler"
  gem "stringio"
end

group :test do
  gem "rspec_junit_formatter"
  gem "simplecov"
  gem "simplecov-lcov"
end

group :development, :test do
  gem "byebug"
  gem "rspec", require: false
  gem "rubocop", require: false
  gem "rubocop-rake", require: false
  gem "rubocop-rspec", require: false
  gem "timecop"
  gem "webmock"
end

gem "aspace_helper_methods", path: "packages/aspace_helper_methods"

gem "caxlsx", "~> 4.5"
gem "roo", "~> 4.0"
