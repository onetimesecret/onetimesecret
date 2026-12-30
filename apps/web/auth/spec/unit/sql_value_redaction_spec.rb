# apps/web/auth/spec/unit/sql_value_redaction_spec.rb
#
# frozen_string_literal: true

# A statement on the auth database has recovery codes, reset keys and email
# addresses in it as literals. When it fails, neither the SQL log nor the
# exception's message may repeat them. The PostgreSQL half, whose driver
# messages differ, is in
# ../integration/full/sql_value_redaction_postgres_spec.rb.
#
# RUN (always via the lane runner — see AGENTS.md):
#   tests/lanes/run unit --only apps/web/auth/spec/unit/sql_value_redaction_spec.rb

require 'logger'
require 'stringio'

require_relative '../spec_helper'
require_relative '../../database_connection'

RSpec.describe Auth::SqlValueRedaction do
  let(:log) { StringIO.new }
  # The application's logger has a trace level, which Logger lacks.
  let(:logger) do
    Logger.new(log).tap { |l| l.define_singleton_method(:trace) { |message| debug(message) } }
  end
  let(:code) { 'recovery-code-value' }
  let(:db) { Auth::DatabaseConnection.open('sqlite::memory:', logger: logger) }

  before do
    db.create_table(:account_recovery_codes) do
      Integer :id
      String :code, null: false
      primary_key [:id, :code]
    end
  end

  after { db.disconnect }

  def failure
    yield
    nil
  rescue Sequel::Error => ex
    ex
  end

  # Everything a handler, a logger or an error tracker can read off it.
  def text_of(exception)
    chain = []
    while exception
      chain << exception.message << exception.inspect
      exception = exception.cause
    end
    chain.join("\n")
  end

  it 'logs a failed statement without its values', :aggregate_failures do
    db[:account_recovery_codes].insert(id: 77, code: code)
    error = failure { db[:account_recovery_codes].insert(id: 77, code: code) }

    expect(error).to be_a(Sequel::UniqueConstraintViolation)
    expect(log.string).to include('ERROR')
      .and include('UNIQUE constraint failed: account_recovery_codes.id')
      .and include('INSERT INTO `account_recovery_codes` (`id`, `code`) VALUES (?, ?)')
    expect(log.string).not_to include(code)
  end

  it 'logs a failed lookup without the code that was looked up', :aggregate_failures do
    db.drop_table(:account_recovery_codes)
    error = failure { db[:account_recovery_codes].where(id: 77, code: "#{code}'quoted").first }

    expect(log.string).to include('no such table: account_recovery_codes')
    expect(log.string).not_to include(code)
    expect(log.string).not_to include('quoted')
    # The sqlite3 gem appends the whole statement to this message.
    expect(error.message).to eq('SQLite3::SQLException: no such table: account_recovery_codes')
    expect(text_of(error)).not_to include(code)
  end

  it 'leaves the values out of the exception while the loggers are detached' do
    db.drop_table(:account_recovery_codes)
    db.loggers.clear

    expect(text_of(failure { db[:account_recovery_codes].where(code: code).first })).not_to include(code)
  end

  it 'logs a value that the driver quotes in its message as a placeholder', :aggregate_failures do
    failure { db[:account_recovery_codes].where(code: "#{code}\0").first }

    expect(log.string).to include('unrecognized token')
    expect(log.string).not_to include(code)
  end

  it 'logs a statement that succeeds without its values', :aggregate_failures do
    db[:account_recovery_codes].where(id: 77, code: code).first

    expect(log.string).to include('WHERE ((`id` = ?) AND (`code` = ?))')
    expect(log.string).not_to include(code)
  end

  it 'keeps an apostrophe in a message that quotes no value' do
    error = RuntimeError.new("PQsocket() can't get socket descriptor")

    expect(described_class.summary(error)).to eq(error.message)
  end

  it 'gives the statement its values' do
    db[:account_recovery_codes].insert(id: 77, code: code)

    expect(db[:account_recovery_codes].where(id: 77, code: code).get(:code)).to eq(code)
  end

  it 'keeps the driver message whole on a connection without a logger' do
    standalone = Auth::DatabaseConnection.open('sqlite::memory:')

    expect(failure { standalone[:missing].where(code: code).first }.message).to include(code)
  ensure
    standalone&.disconnect
  end
end
