# apps/web/auth/spec/integration/full/migrations/migration_reset_postgres_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'climate_control'
require 'support/helpers/migration_test_helpers'

RSpec.describe MigrationTestHelpers, :postgres_database do
  include MigrationTestHelpers

  let(:superuser_url) { 'postgresql://admin:dummy@invalid/test' }
  let(:migration_url) { 'postgresql://migrator:dummy@invalid/test' }
  let(:caller_db) { instance_double(Sequel::Postgres::Database, database_type: :postgres) }
  let(:elevated_db) { instance_double(Sequel::Postgres::Database, tables: []) }

  around do |example|
    ClimateControl.modify(
      AUTH_DATABASE_URL_TEST_SUPERUSER: superuser_url,
      AUTH_DATABASE_URL_MIGRATIONS: migration_url,
    ) { example.run }
  end

  it 'resets with the migrator if the superuser cannot connect' do
    expect(Sequel).to receive(:connect).with(superuser_url).ordered
      .and_raise(Sequel::DatabaseConnectionError, superuser_url)
    expect(Sequel).to receive(:connect).with(migration_url).ordered.and_return(elevated_db)
    expect(elevated_db).to receive(:run).with(/DROP FUNCTION/)
    expect(elevated_db).to receive(:disconnect)

    expect { drop_all_tables(db: caller_db) }.not_to output.to_stderr
  end

  it 'tries a shared elevated URL once before falling back to the caller' do
    ClimateControl.modify(AUTH_DATABASE_URL_MIGRATIONS: superuser_url) do
      expect(Sequel).to receive(:connect).with(superuser_url).once.and_raise(URI::InvalidURIError, superuser_url)
      expect(caller_db).to receive(:tables).and_return([])
      expect(caller_db).to receive(:run).with(/DROP FUNCTION/)

      drop_all_tables(db: caller_db)
    end
  end

  it 'stops without printing credentials when no connection can reset the database' do
    expect(Sequel).to receive(:connect).twice.and_raise(Sequel::DatabaseConnectionError, superuser_url)
    expect(caller_db).to receive(:tables).and_raise(Sequel::DatabaseError, migration_url)

    expect do
      expect { drop_all_tables(db: caller_db) }.to raise_error(RuntimeError, /PostgreSQL test reset failed/) do |error|
        expect(error.message).to include('superuser connection', 'migrator connection', 'caller cleanup')
        expect(error.full_message).not_to include('dummy')
        expect(error.cause).to be_nil
      end
    end.not_to output.to_stderr
  end

  it 'disconnects and stops on a failed drop without retrying a partial reset' do
    expect(Sequel).to receive(:connect).with(superuser_url).once.and_return(elevated_db)
    expect(elevated_db).to receive(:run).and_raise(Sequel::DatabaseError, superuser_url)
    expect(elevated_db).to receive(:disconnect)

    expect { drop_all_tables(db: caller_db) }.to raise_error(RuntimeError, /PostgreSQL test reset failed/) do |error|
      expect(error.full_message).not_to include('dummy')
    end
  end

  it 'uses the caller without disconnecting it when there is no distinct elevated URL' do
    ClimateControl.modify(AUTH_DATABASE_URL_TEST_SUPERUSER: '', AUTH_DATABASE_URL_MIGRATIONS: ENV['AUTH_DATABASE_URL']) do
      expect(Sequel).not_to receive(:connect)
      expect(caller_db).to receive(:tables).and_return([])
      expect(caller_db).to receive(:run).with(/DROP FUNCTION/)

      drop_all_tables(db: caller_db)
    end
  end

  # The two suite-level setups reset through the same helper, so they get
  # the same connection order and the same stop on a failed reset.
  describe 'suite setup' do
    it 'resets the full-mode suite database through the shared helper' do
      expect(PostgresTestReset).to receive(:reset!).with(FullModeSuiteDatabase.database)

      FullModeSuiteDatabase.send(:clean_postgres_for_setup)
    end

    it 'resets the PostgreSQL suite database through the shared helper' do
      expect(PostgresTestReset).to receive(:reset!).with(PostgresModeSuiteDatabase.database)

      PostgresModeSuiteDatabase.send(:clean_database_for_setup)
    end
  end
end
