# frozen_string_literal: true

# Compares collection membership as a uuid[] on the parent row with a join table.
#   docker compose run --rm test bundle exec ruby bench/collection_membership.rb
# SIZES (comma-separated member counts) and REPS override the defaults.
require 'bundler/setup'
require 'securerandom'
require 'sequel'

module Bench
  # Shared setup: one large parent among many small ones, so the indexes have realistic breadth.
  class Store
    attr_reader :parent

    def initialize(db)
      @db = db
    end

    def reset(size)
      @db.run(schema)
      @db.run("INSERT INTO bench_works (metadata) SELECT '{\"title\": \"small\"}' FROM generate_series(1, 1000)")
      @parent = @db[:bench_works].insert(metadata: Sequel.pg_jsonb('title' => 'large'))
      fill(size)
    end

    def wal_bytes
      @db.get(Sequel.lit("pg_wal_lsn_diff(pg_current_wal_insert_lsn(), '0/0')")).to_f
    end

    def bytes
      %w[bench_works bench_memberships].sum do |table|
        @db.get(Sequel.lit('pg_total_relation_size(to_regclass(?))', table)) || 0
      end
    end

    private

    attr_reader :db

    def works = db[:bench_works]
    def large = works.where(id: parent)
  end

  # member_ids uuid[] on the parent, GIN-indexed for "which collections is this in?".
  class ArrayStore < Store
    def name = 'array'

    def schema = <<~SQL
      DROP TABLE IF EXISTS bench_memberships, bench_works;
      CREATE TABLE bench_works (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), metadata jsonb,
                                member_ids uuid[] NOT NULL DEFAULT '{}');
      CREATE INDEX ON bench_works USING gin (member_ids);
    SQL

    def fill(size)
      fill_sql = 'UPDATE bench_works SET member_ids = ARRAY(SELECT gen_random_uuid() FROM generate_series(1, ?))'
      db.run(Sequel.lit("#{fill_sql} WHERE id <> ?", 10, parent))
      db.run(Sequel.lit("#{fill_sql} WHERE id = ?", size, parent))
    end

    def sample(count, from) = page(from, count).to_a

    def append(member) = large.update(member_ids: change(:array_append, member))
    def parents_of(member) = works.where(Sequel.lit('member_ids @> ARRAY[?]::uuid[]', member)).select_map(:id)
    def page(offset, limit) = large.get(Sequel.lit('member_ids[?:?]', offset + 1, offset + limit))
    def remove(member) = large.update(member_ids: change(:array_remove, member))
    def count = large.get(Sequel.function(:cardinality, :member_ids))

    private

    def change(function, member) = Sequel.function(function, :member_ids, Sequel.cast(member, :uuid))
  end

  # bench_memberships(parent_id, member_id, position); position comes from an identity column, so
  # concurrent appends don't contend on the parent row.
  class JoinStore < Store
    def name = 'join table'

    def schema = <<~SQL
      DROP TABLE IF EXISTS bench_memberships, bench_works;
      CREATE TABLE bench_works (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), metadata jsonb);
      CREATE TABLE bench_memberships (parent_id uuid NOT NULL, member_id uuid NOT NULL,
                                      position bigint GENERATED ALWAYS AS IDENTITY,
                                      PRIMARY KEY (parent_id, position));
      CREATE INDEX ON bench_memberships (member_id);
    SQL

    def fill(size)
      insert = 'INSERT INTO bench_memberships (parent_id, member_id) SELECT w.id, gen_random_uuid()'
      db.run(Sequel.lit("#{insert} FROM bench_works w, generate_series(1, 10) WHERE w.id <> ?", parent))
      db.run(Sequel.lit("#{insert} FROM bench_works w, generate_series(1, ?) WHERE w.id = ?", size, parent))
      db.run('ANALYZE bench_memberships')
    end

    def sample(count, from) = members.order(:position).offset(from).limit(count).select_map(:member_id)

    def append(member) = memberships.insert(parent_id: parent, member_id: member)
    def parents_of(member) = memberships.where(member_id: member).select_map(:parent_id)
    def page(offset, limit) = members.order(:position).offset(offset).limit(limit).select_map(:member_id)
    def remove(member) = members.where(member_id: member).delete
    def count = members.count

    private

    def memberships = db[:bench_memberships]
    def members = memberships.where(parent_id: parent)
  end

  # Times each operation on each store at each collection size and prints markdown tables.
  class Runner
    WRITERS = 8

    def initialize(db, sizes:, reps:)
      @stores = [ArrayStore.new(db), JoinStore.new(db)]
      @sizes = sizes
      @reps = reps
    end

    def call
      @sizes.each do |size|
        results = @stores.to_h { |store| [store.name, measure(store, size)] }
        print_table(size, results)
      end
    end

    private

    attr_reader :reps

    def measure(store, size)
      store.reset(size)
      { **appends(store), 'concurrent appends/s' => concurrent_rate(store), **reads(store, size),
                          'remove ms' => removals(store, size), 'size MB' => (store.bytes / 1e6).round(1) }
    end

    def reads(store, size)
      lookups = store.sample(reps, size / 3)
      { 'reverse lookup ms' => median { |i| store.parents_of(lookups[i]) },
        'page of 100 (middle) ms' => median { store.page(size / 2, 100) },
        'count ms' => median { store.count } }
    end

    def removals(store, size)
      members = store.sample(reps, size / 2)
      median { |i| store.remove(members[i]) }
    end

    def appends(store)
      wal = store.wal_bytes
      ms = median { store.append(SecureRandom.uuid) }
      { 'append ms' => ms, 'WAL per append KB' => ((store.wal_bytes - wal) / reps / 1e3).round(1) }
    end

    def concurrent_rate(store)
      each = [reps / 2, 1].max
      writers = -> { Array.new(WRITERS) { Thread.new { each.times { store.append(SecureRandom.uuid) } } } }
      seconds = elapsed { writers.call.each(&:join) }
      (WRITERS * each / seconds).round
    end

    def median(&)
      times = Array.new(reps) { |i| elapsed { yield i } * 1000 }.sort
      times[reps / 2].round(2)
    end

    def elapsed
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      yield
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
    end

    def print_table(size, results)
      names = results.keys
      puts "\n### #{size} members\n\n| | #{names.join(' | ')} |\n|---|#{'---:|' * names.size}"
      results.values.first.each_key do |metric|
        puts "| #{metric} | #{names.map { |name| results[name][metric] }.join(' | ')} |"
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  db = Sequel.connect(ENV.fetch('DATABASE_URL'), max_connections: Bench::Runner::WRITERS)
  db.extension :pg_json, :pg_array
  sizes = ENV.fetch('SIZES', '1000,10000,100000').split(',').map { Integer(it) }
  Bench::Runner.new(db, sizes:, reps: Integer(ENV.fetch('REPS', '50'))).call
  db.run('DROP TABLE IF EXISTS bench_memberships, bench_works')
end
