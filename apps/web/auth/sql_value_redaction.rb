# apps/web/auth/sql_value_redaction.rb
#
# frozen_string_literal: true

require 'sequel'

module Auth
  # Keeps the values of a statement out of the log and out of the message of
  # the exception that a failed statement raises.
  #
  # Sequel writes a statement with its values as literals, and the authdb's
  # values include recovery codes, reset keys and email addresses. It logs a
  # failed statement at error level whatever `sql_log_level` is, so any
  # database error put them in the log. They reach it three ways:
  #
  # - The logged statement. Sequel's sql_log_normalizer extension replaces
  #   each literal with "?", at trace level too.
  # - The driver's message, which Sequel logs with the statement and copies
  #   into the exception it raises. Handlers all over the application log that
  #   message. The sqlite3 gem appends the statement to it (see
  #   .forget_statement). PostgreSQL appends the row or the key ("DETAIL:
  #   Failing row contains ...") and an excerpt of the statement ("LINE 1:
  #   ..."), which .terse_errors turns off.
  # - The primary line of the driver's message, in the few cases that quote a
  #   value (see .summary). This covers Sequel's own log line. The exception
  #   keeps the primary line: in PostgreSQL's class 22 (`invalid input syntax
  #   for type bigint: "..."`) that is a value for a column that is not text,
  #   and in SQLite's `unrecognized token` one with a NUL byte.
  #
  # Limit: sql_log_normalizer reads the statements that Sequel builds. Raw SQL
  # with an apostrophe in a comment or an identifier, or with a `$$` or `E''`
  # string, can keep its values. Bind the values of raw SQL, or leave such
  # quoting out.
  #
  # The error class, the constraint, table and column names and the shape of
  # the statement all stay.
  module SqlValueRedaction
    # SQLSTATE class 22, data exception: the primary line quotes the value.
    DATA_EXCEPTION = '22'

    # @param db [Sequel::Database]
    # @return [Sequel::Database] db
    def self.apply(db)
      db.extension :sql_log_normalizer
      db.extend(self)
      db
    end

    # For a connection's after_connect. PostgreSQL then sends the primary line
    # and the position only. Error fields (constraint, table, column) are not
    # affected. No effect on a SQLite connection.
    #
    # @param conn [PG::Connection, SQLite3::Database]
    def self.terse_errors(conn)
      conn.set_error_verbosity(::PG::PQERRORS_TERSE) if conn.respond_to?(:set_error_verbosity)
    end

    # SQLite3::Exception#message appends the statement it was raised for, when
    # it has one. There is no public way to make it leave that out.
    #
    # @param exception [Exception]
    def self.forget_statement(exception)
      exception.instance_variable_set(:@sql, nil) if exception.respond_to?(:sql_offset) && exception.sql
    end

    # One line for the log that says what failed, without the value it failed
    # on.
    #
    # @param exception [Exception]
    # @return [String]
    def self.summary(exception)
      code = sqlstate(exception)
      return "SQLSTATE #{code}" if code&.start_with?(DATA_EXCEPTION)

      # A quoted token that starts with an apostrophe is a literal, as in
      # SQLite's `unrecognized token: "'..."`. Any other is a name.
      line = exception.message.to_s.scrub.strip.lines.first.to_s.chomp.sub(/"'.*/, '"?"')
      code ? "SQLSTATE #{code} #{line}" : line
    end

    def self.sqlstate(exception)
      return unless defined?(::PG::Error) && exception.is_a?(::PG::Error)

      exception.result&.error_field(::PG::PG_DIAG_SQLSTATE)
    end
    private_class_method :sqlstate

    # Overrides Sequel::Database#log_exception. The message is the statement,
    # already normalized by sql_log_normalizer.
    def log_exception(exception, message)
      SqlValueRedaction.forget_statement(exception)
      log_each(:error, "#{exception.class}: #{SqlValueRedaction.summary(exception)}: #{message}")
    end

    private

    # Overrides Sequel::Database#raise_error, which copies the driver's
    # message into the Sequel exception and keeps the driver's as its cause.
    def raise_error(exception, ...)
      SqlValueRedaction.forget_statement(exception)
      super
    end
  end
end
