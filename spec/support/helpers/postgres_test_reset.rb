# spec/support/helpers/postgres_test_reset.rb
#
# frozen_string_literal: true

require 'sequel'
require 'uri'

# One reset of the PostgreSQL test database, shared by every caller that
# needs migrations to re-run from scratch:
#
#   - MigrationTestHelpers#drop_all_tables (migration specs)
#   - FullModeSuiteDatabase (suite setup for the DB-agnostic full-mode specs)
#   - PostgresModeSuiteDatabase (suite setup for the PostgreSQL-only specs)
#
# The reset needs a connection that can drop the migration objects. It
# tries AUTH_DATABASE_URL_TEST_SUPERUSER, then AUTH_DATABASE_URL_MIGRATIONS,
# then the caller's own connection, and stops with an error when none of
# them can do it.
module PostgresTestReset
  # Functions the migrations create. System and extension functions (citext
  # and the like) are left alone.
  MIGRATION_FUNCTIONS = %w[
    rodauth_get_salt
    rodauth_valid_password_hash
    cleanup_expired_tokens
    update_last_login_time
    cleanup_expired_tokens_extended
    update_accounts_updated_at
    update_session_last_use
    cleanup_old_audit_logs
    get_account_security_summary
  ].freeze

  module_function

  # @param db [Sequel::Database, nil] the caller's connection, used when no
  #   distinct elevated URL is set or reachable
  # @raise [RuntimeError] when no connection could reset the database. The
  #   message names the roles tried and never a connection URL.
  def reset!(db)
    attempts     = []
    cleanup_role = 'caller'
    urls         = ENV.values_at('AUTH_DATABASE_URL_TEST_SUPERUSER', 'AUTH_DATABASE_URL_MIGRATIONS')
    urls.uniq.each do |url|
      next if url.to_s.strip.empty? || url == ENV['AUTH_DATABASE_URL']

      role = url == urls.first ? 'superuser' : 'migrator'
      begin
        elevated_db = Sequel.connect(url)
      rescue Sequel::Error, URI::Error, ArgumentError => e
        attempts << "#{role} connection (#{e.class})"
        next
      end

      # Once a drop starts, a retry could mask a partially completed reset.
      cleanup_role = role
      begin
        return drop_migration_objects(elevated_db)
      ensure
        elevated_db.disconnect
      end
    end

    drop_migration_objects(db)
  rescue StandardError => e
    # Driver messages and chained exceptions can include the connection URL.
    attempts << "#{cleanup_role} cleanup (#{e.class})"
    raise "PostgreSQL test reset failed: #{attempts.join(', ')}", cause: nil
  end

  # Drop every table in the public schema, schema_info included, and the
  # functions the migrations create.
  #
  # Uses DROP TABLE CASCADE instead of DROP SCHEMA because onetime_migrator
  # doesn't own the public schema in CI (postgres does). Table owners can
  # drop their own tables, but only schema owners can drop schemas.
  def drop_migration_objects(db)
    tables = db.tables
    if tables.any?
      table_list = tables.map { |t| db.literal(Sequel.identifier(t)) }.join(', ')
      db.run "DROP TABLE IF EXISTS #{table_list} CASCADE"
    end

    db.run "DROP FUNCTION IF EXISTS #{MIGRATION_FUNCTIONS.join(', ')} CASCADE"
  end
end
