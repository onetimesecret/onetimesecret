# apps/web/auth/database_connection.rb
#
# frozen_string_literal: true

require 'sequel'
require_relative '../../../lib/onetime/utils/uri_redaction'
require_relative 'sql_value_redaction'

module Auth
  # Opens authdb connections. Depends on Sequel alone, so the standalone
  # `rake auth:migrate` task opens its connection here without loading the
  # application. Auth::Database.connect wraps it with the application's SQL
  # logger; every authdb connection goes through .open.
  module DatabaseConnection
    # How long a SQLite connection waits for a lock another connection holds.
    # Sequel's own default for its `:timeout` option.
    SQLITE_BUSY_TIMEOUT_MS = 5_000

    # The names PostgreSQL gives a session that is in UTC all year.
    UTC_ZONE_NAMES = %r{\A(?:Etc/)?(?:UTC|UCT|GMT|GMT[+-]?0|Zulu|Universal|Greenwich)\z}i

    # Open an authdb connection. The one place connection options live, so
    # the app, migration, probe and rake connections cannot drift.
    #
    # ## SQLite: two settings, and both are needed
    #
    # Concurrent sign-ups answered 500 (`SQLite3::BusyException: database is
    # locked` on the accounts INSERT): 7 of 8 parallel POST
    # /auth/create-account on a file-backed authdb. Two separate causes, and
    # fixing either alone changes nothing (measured with four threads that
    # each read, then insert, inside a transaction: three of four fail under
    # either fix alone, none under both):
    #
    # 1. `transaction_mode = :immediate`. Rodauth's create-account reads inside
    #    its transaction before it inserts. Under SQLite's default DEFERRED
    #    mode two connections then both hold a SHARED lock and both ask to
    #    upgrade; SQLite refuses the second AT ONCE, without consulting the
    #    busy handler, because waiting would deadlock. BEGIN IMMEDIATE takes
    #    the write lock up front, where waiting is safe. Read-only
    #    transactions queue behind writers too; on a single-instance SQLite
    #    authdb that is the price of not failing.
    #
    # 2. `busy_handler_timeout=` in place of `busy_timeout`. Sequel's
    #    `:timeout` option calls sqlite3_busy_timeout, which sleeps inside C
    #    while holding Ruby's GVL. In a threaded server the thread that owns
    #    the lock is then unable to run and release it: every waiter burns
    #    the whole timeout and fails anyway. The sqlite3 gem's
    #    busy_handler_timeout= does the same wait and releases the GVL between
    #    attempts. It is set per connection, after Sequel's own setting, which
    #    it replaces.
    #
    # A wait that still outlasts the timeout raises as before. Reaching it
    # takes more queued writers than the server has threads.
    #
    # Migration connections need the same: several processes booting at once
    # run migrations against the same SQLite file.
    #
    # PostgreSQL needs none of this: a duplicate insert waits on the row and
    # then raises a unique violation, which Rodauth handles. A multi-host
    # PostgreSQL URL is converted to a connection hash first (see
    # .parse_postgres_multihost_url).
    #
    # ## PostgreSQL: the zone of the timestamp columns
    #
    # See .read_in_server_zone.
    #
    # ## Logging
    #
    # A connection with a logger never writes a statement's values to it, and
    # its exceptions leave them out too: see Auth::SqlValueRedaction. One
    # without a logger is `rake auth:migrate` and the standalone migration
    # path, where the operator reads the error directly and needs the row that
    # PostgreSQL names in it.
    #
    # @param connection_opts [String, Hash] a database URL or a Sequel
    #   connection hash
    # @param logger [#info, nil] SQL logger, logged at trace level; nil for none
    # @return [Sequel::Database]
    def self.open(connection_opts, logger: nil)
      connection_opts = parse_postgres_multihost_url(connection_opts) if multihost_postgres_url?(connection_opts)

      sqlite  = connection_opts.is_a?(String) && connection_opts.start_with?('sqlite')
      options = logger ? { logger: logger, sql_log_level: :trace } : {} # SQL at trace level for safety

      if sqlite
        options[:timeout]       = SQLITE_BUSY_TIMEOUT_MS
        options[:after_connect] = ->(conn) { conn.busy_handler_timeout = SQLITE_BUSY_TIMEOUT_MS if conn.respond_to?(:busy_handler_timeout=) }
      elsif logger
        options[:after_connect] = ->(conn) { SqlValueRedaction.terse_errors(conn) }
      end

      begin
        db = Sequel.connect(connection_opts, **options)
      rescue URI::InvalidURIError
        raise unless connection_opts.is_a?(String)

        # URI.parse quotes the whole URL, password included. A password with
        # an unescaped "#", "@" or "%" is enough to land here. cause: nil,
        # or the original message still travels with the new one.
        raise URI::InvalidURIError, "bad URI (is not URI?): #{redact_url(connection_opts)}", cause: nil
      end

      db.extension :date_arithmetic
      SqlValueRedaction.apply(db) if logger
      db.transaction_mode = :immediate if sqlite
      read_in_server_zone(db, logger) if db.database_type == :postgres
      db
    end

    # The timestamp columns have no zone. PostgreSQL fills them with the wall
    # clock of its session's zone, and Sequel reads and writes them in the
    # host's zone unless the database object has one. Where the two differ,
    # Rodauth's comparisons with Ruby's clock are off by the difference: the
    # pause between two reset, unlock or sign-in mails, and the end of a
    # lockout.
    #
    # A server in UTC, which is the deployment convention, is read as UTC,
    # whatever the host's zone is.
    #
    # A server in another zone is left alone. Its rows are right where the
    # host has that zone too, and moving the session to UTC would shift every
    # stored time by the offset: on one side of UTC, keys and sessions would
    # last longer than they were issued for. Sequel can be given a named zone,
    # but raises for a stored time in the hour that daylight saving time
    # skips. So a difference, now or in the other half of the year, is logged
    # for the operator to end.
    #
    # @param db [Sequel::Database] a PostgreSQL connection
    # @param logger [#warn, nil]
    def self.read_in_server_zone(db, logger)
      zone = db.get(Sequel.function(:current_setting, 'TimeZone')).to_s
      return db.timezone = :utc if zone.match?(UTC_ZONE_NAMES)

      return if logger.nil?

      year  = Time.now.year
      apart = [1, 7].map do |month|
        server = db.get(Sequel.lit('EXTRACT(TIMEZONE FROM make_timestamptz(?, ?, 1, 12, 0, 0))', year, month)).to_i
        (server - Time.local(year, month, 1, 12).utc_offset).abs / 60
      end
      return if apart.all?(&:zero?)

      logger.warn(
        "[authdb] The database server's time zone (#{zone}) is not the time zone of this host: they are " \
        "#{apart.first} minutes apart in January and #{apart.last} in July. The pauses between account emails and " \
        "the end of a lockout are off by that much. Give this host the server's time zone. Before that, stop the " \
        'application and run "UPDATE account_otp_keys SET last_use = LOCALTIMESTAMP" on the auth database as the ' \
        "application's user",
      )
    end
    private_class_method :read_in_server_zone

    # ## Reading timestamp columns
    #
    # The authdb's timestamp columns are naive (timestamp without time zone
    # on PostgreSQL, text on SQLite).
    #
    # On PostgreSQL every writer uses the session's zone, UTC under the
    # deployment convention. .open tells Sequel so when the server says UTC,
    # and a value then comes back as the UTC Time it is.
    #
    # On SQLite, .open does not pin Sequel's database timezone, so Sequel
    # returns a stored wall clock labelled with the host's zone. Time#to_i on
    # that value is off by the host's UTC offset whenever the wall clock was
    # written in another zone, and which zone that is depends on the writer:
    #
    # - A trigger (raw CURRENT_TIMESTAMP, e.g. accounts.updated_at) writes
    #   UTC.
    # - Sequel::CURRENT_TIMESTAMP, which the migrations' column defaults
    #   (accounts.created_at, audit log `at`) and Rodauth's own writes go
    #   through, is rewritten by Sequel to
    #   datetime(CURRENT_TIMESTAMP, 'localtime') unless the connection sets
    #   current_timestamp_utc: the host's LOCAL wall clock, baked into the
    #   schema's defaults at migration time. Sequel reads those back in the
    #   same zone, so Rodauth's comparisons with Ruby's clock are right.
    #
    # The SQLite test connections pin timezone and current_timestamp_utc to
    # UTC (apps/web/auth/spec/spec_helper.rb). Pinning both here also needs
    # the SQLite defaults rebuilt, so it is a change of its own. Until then,
    # readers convert with the two helpers below, on both databases.

    # The instant of a wall clock the database wrote in UTC (a PostgreSQL
    # NOW(), a SQLite trigger's CURRENT_TIMESTAMP), whatever zone Sequel
    # labelled it with. Correct with or without a pinned database timezone:
    # a pinned connection already returns the UTC components.
    #
    # @param value [Time, DateTime, nil] as read from the row
    # @return [Time, nil] in UTC
    def self.utc_timestamp(value)
      return if value.nil? || !value.respond_to?(:to_time)

      wall = value.to_time
      Time.utc(wall.year, wall.month, wall.day, wall.hour, wall.min, wall.sec) + wall.subsec
    end

    # The instant of a column the database filled through
    # Sequel::CURRENT_TIMESTAMP (a column default, a Rodauth write): UTC,
    # except on a SQLite connection that leaves current_timestamp_utc unset,
    # where it is the host's local wall clock and Sequel's own read is right.
    #
    # @param db [Sequel::Database] the connection the value was read on
    # @param value [Time, DateTime, nil] as read from the row
    # @return [Time, nil]
    def self.timestamp(db, value)
      return if value.nil? || !value.respond_to?(:to_time)
      return value.to_time if db.database_type == :sqlite && !db.current_timestamp_utc

      utc_timestamp(value)
    end

    # A connection URL with its userinfo and query string replaced by "***",
    # for exception messages. libpq takes a password in either place
    # (`?password=`). Shares a dependency-free primitive with the application:
    # everything up to the LAST "@" counts as userinfo, so an unescaped "@" in
    # a password redacts too much rather than printing the rest of it. A "?"
    # before that "@" is either in the password or starts a query with an "@"
    # in it (`?password=p@ss`); neither split is safe, so everything after the
    # scheme is redacted. A SQLite URL has no userinfo: its path is kept whole
    # and only its query is masked.
    #
    #   redact_url('postgresql://u:s3cret@h1,h2/db?sslmode=require')
    #   #=> "postgresql://***@h1,h2/db?***"
    #
    # @param url [String]
    # @return [String]
    def self.redact_url(url)
      ::OnetimeUriRedaction.redact(url)
    end

    # PostgreSQL multi-host URLs (host1:port1,host2:port2) are not valid URIs.
    #
    # @param connection_opts [String, Hash]
    # @return [Boolean]
    def self.multihost_postgres_url?(connection_opts)
      connection_opts.is_a?(String) &&
        connection_opts.start_with?('postgresql://') &&
        connection_opts.split('?').first.include?(',')
    end

    # Parses PostgreSQL multi-host connection URLs into Sequel connection hash.
    #
    # PostgreSQL libpq supports comma-separated hosts for failover:
    #   postgresql://user:pass@host1:5432,host2:5432/dbname?sslmode=require
    #
    # But this isn't a valid RFC 3986 URI, so Ruby's URI.parse fails.
    # Sequel needs either a single-host URL or a connection hash.
    #
    # This method extracts the first (primary) host and converts the URL
    # to a Sequel connection hash, which pg gem will handle correctly.
    #
    # @param url [String] PostgreSQL connection URL with comma-separated hosts
    # @return [Hash] Sequel connection parameters
    def self.parse_postgres_multihost_url(url)
      # Extract components using regex since URI.parse won't work
      match = url.match(
        %r{
                ^postgresql://
                (?:([^:@]+)(?::([^@]+))?@)?  # user:password (optional)
                ([^,/]+)                      # first host:port
                (?:,[^/]+)?                   # additional hosts (ignored - use primary)
                (?:/([^?]+))?                 # database name
                (?:\?(.+))?                   # query params
              }x,
      )

      raise ArgumentError, "Invalid PostgreSQL URL format: #{redact_url(url)}" unless match

      user, password, host_port, database, query_string = match.captures

      # Parse host and port from first host
      host, port = host_port.split(':')
      port     ||= '5432'

      # Parse query parameters
      params = {}
      if query_string
        query_string.split('&').each do |param|
          key, value         = param.split('=', 2)
          params[key.to_sym] = value
        end
      end

      # Build Sequel connection hash
      opts = {
        adapter: 'postgres',
        host: host,
        port: port.to_i,
        database: database || 'postgres',
      }

      opts[:user]     = user if user
      opts[:password] = password if password

      # Map PostgreSQL connection params to pg gem options
      opts[:sslmode] = params[:sslmode] if params[:sslmode]

      opts
    end
  end
end
