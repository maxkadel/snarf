# frozen_string_literal: true

namespace :db do
  desc 'Run migrations (VERSION=<timestamp> migrates up or down to it; VERSION=0 rolls back all)'
  task :migrate do
    version = ENV.fetch('VERSION', nil)
    Snarf::Migrations.run(target: version && Integer(version))
  end

  desc 'Create db/migrate/<timestamp>_<name>.rb'
  task :new_migration, [:name] do |_task, args|
    puts Snarf::Migrations.generate(args[:name] || abort('usage: rake "db:new_migration[name]"'))
  end
end
