# frozen_string_literal: true

require 'fileutils'
require 'tmpdir'
require_relative '../../config/boot'

RSpec.describe Snarf::Migrations do
  describe '.run' do
    it 'runs timestamped migrations from db/migrate against the app database' do
      allow(Sequel::TimestampMigrator).to receive(:run)
      described_class.run(target: 20_260_101_000_000)
      expect(Sequel::TimestampMigrator).to have_received(:run)
        .with(Snarf::DB, described_class::DIR, target: 20_260_101_000_000, use_advisory_lock: true)
    end
  end

  describe '.generate' do
    let(:dir) { Dir.mktmpdir }
    let(:time) { Time.utc(2026, 12, 19, 8, 30, 15) }

    after { FileUtils.remove_entry(dir) }

    it 'writes an empty change migration named with a UTC timestamp', :aggregate_failures do
      path = described_class.generate('create_widgets', dir: dir, time:)
      expect(path).to eq(File.join(dir, '20261219083015_create_widgets.rb'))
      expect(File.read(path)).to eq(described_class::TEMPLATE)
    end

    it 'rejects names that are not snake_case' do
      expect { described_class.generate('Create Widgets', dir: dir) }.to raise_error(ArgumentError, /snake_case/)
    end
  end
end
