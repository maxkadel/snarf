# frozen_string_literal: true

Sequel.extension :migration

module Snarf
  # Sequel timestamped migrations.
  module Migrations
    DIR = File.join(Snarf.root, 'db/migrate')
    TEMPLATE = <<~MIGRATION
      # frozen_string_literal: true

      Sequel.migration do
        change do
        end
      end
    MIGRATION

    def self.run(db: Snarf::DB, dir: DIR, target: nil)
      Sequel::TimestampMigrator.run(db, dir, target:, use_advisory_lock: true)
    end

    def self.generate(name, dir: DIR, time: Time.now.utc)
      unless name.match?(/\A[a-z][a-z0-9_]*\z/)
        raise ArgumentError, "migration name must be snake_case: #{name.inspect}"
      end

      File.join(dir, "#{time.strftime('%Y%m%d%H%M%S')}_#{name}.rb").tap { |path| File.write(path, TEMPLATE) }
    end
  end
end
