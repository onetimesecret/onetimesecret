# apps/web/auth/spec/integration/full/sql_value_redaction_postgres_spec.rb
#
# frozen_string_literal: true

# PostgreSQL repeats values in its error messages: the conflicting key, the
# failing row, an excerpt of the statement. None of them may reach the SQL log
# or the exception's message. See ../../unit/sql_value_redaction_spec.rb for
# SQLite and the statement itself.
#
# RUN (always via the lane runner — see AGENTS.md):
#   tests/lanes/run full-pg --only apps/web/auth/spec/integration/full/sql_value_redaction_postgres_spec.rb

require 'logger'
require 'stringio'

require_relative '../../spec_helper'

RSpec.describe 'Auth::SqlValueRedaction on PostgreSQL', :full_auth_mode, :postgres_database, type: :integration do
  let(:log) { StringIO.new }
  let(:logger) do
    Logger.new(log).tap { |l| l.define_singleton_method(:trace) { |message| debug(message) } }
  end
  let(:code) { 'recovery-code-value' }
  # One pooled connection: the table below is temporary, so it exists on the
  # connection that made it and nowhere else.
  let(:db) { Auth::Database.connect(ENV.fetch('AUTH_DATABASE_URL'), logger: logger) }

  around do |example|
    db.synchronize { example.run }
  ensure
    db.disconnect
  end

  before do
    db.create_table(:redaction_codes, temp: true) do
      Integer :id
      String :code, null: false
      String :label, null: false
      unique [:id, :code], name: :redaction_codes_key
    end
    db[:redaction_codes].insert(id: 77, code: code, label: 'first')
  end

  def failure
    yield
    nil
  rescue Sequel::Error => ex
    ex
  end

  it 'leaves the conflicting key out', :aggregate_failures do
    error = failure { db[:redaction_codes].insert(id: 77, code: code, label: 'second') }

    expect(error).to be_a(Sequel::UniqueConstraintViolation)
    expect(error.message).to include('redaction_codes_key')
    expect([error.message, error.cause.message].join).not_to include(code)
    expect(log.string).to include('ERROR').and include('SQLSTATE 23505').and include('redaction_codes_key').and include('VALUES (?, ?, ?)')
    expect(log.string).not_to include(code)
  end

  it 'leaves the failing row out', :aggregate_failures do
    error = failure { db[:redaction_codes].where(id: 77).update(label: nil) }

    expect(error).to be_a(Sequel::NotNullConstraintViolation)
    expect([error.message, error.cause.message].join).not_to include(code)
    expect(log.string).to include('null value in column "label"')
    expect(log.string).not_to include(code)
  end

  it 'leaves the excerpt of the statement out', :aggregate_failures do
    error = failure { db[:redaction_codes].where(code: code, missing: 1).first }

    expect(error.message).to include('column "missing" does not exist')
    expect([error.message, error.cause.message].join).not_to include(code)
    expect(log.string).not_to include(code)
  end

  it 'logs the SQLSTATE alone when the primary line quotes the value', :aggregate_failures do
    failure { db[:redaction_codes].where(id: code).first }

    expect(log.string).to include('SQLSTATE 22P02')
    expect(log.string).not_to include(code)
  end

  it 'still reports the constraint in the error fields' do
    error = failure { db[:redaction_codes].insert(id: 77, code: code, label: 'second') }

    expect(db.error_info(error)[:constraint]).to eq('redaction_codes_key')
  end
end
