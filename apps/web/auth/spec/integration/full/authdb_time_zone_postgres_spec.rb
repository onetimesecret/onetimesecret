# apps/web/auth/spec/integration/full/authdb_time_zone_postgres_spec.rb
#
# frozen_string_literal: true

# The authdb's timestamp columns have no zone, so a value is right only when
# the PostgreSQL session that writes it and the Ruby process that reads it
# agree on one. Auth::DatabaseConnection.open sets UTC on both sides. Without
# that, Rodauth read `email_last_sent` and the lockout deadline off by the
# difference between the two zones: the pause between two reset mails was
# skipped or lasted for hours, and a lockout ended early or late.
#
# TZ is the process's zone. PGTZ is what libpq asks the server for when a
# connection opens; here it stands in for the server's own TimeZone setting.
#
# RUN (always via the lane runner — see AGENTS.md):
#   tests/lanes/run full-pg --only apps/web/auth/spec/integration/full/authdb_time_zone_postgres_spec.rb

require 'logger'

require_relative '../../spec_helper'

RSpec.describe 'Time zone of an authdb connection on PostgreSQL', :full_auth_mode, :postgres_database, type: :integration do
  let(:url)        { ENV.fetch('AUTH_DATABASE_URL') }
  let(:db)         { Auth::Database.connect(url, logger: Logger.new(IO::NULL).tap { |l| l.define_singleton_method(:trace) { |*| nil } }) }
  let(:email)      { "authdb-time-zone-#{SecureRandom.hex(8)}@example.com" }
  let(:account_id) { create_verified_account(db: setup_db, email: email)[:id] }
  let(:reset_keys) { db[:account_password_reset_keys].where(id: account_id) }
  let(:lockouts)   { db[:account_lockouts].where(id: account_id) }

  let(:app) { create_rodauth_app(db: db, features: [:base, :login, :logout, :reset_password, :lockout]) }

  let(:rodauth) do
    env     = { 'REQUEST_METHOD' => 'GET', 'PATH_INFO' => '/', 'rack.input' => StringIO.new, 'rack.session' => {} }
    request = Roda::RodaRequest.new(app.new(env), env)
    app.rodauth.new(request.scope).tap { |r| r.account_from_login(email) }
  end

  def with_zones(process:, server:)
    was = ENV.to_h.slice('TZ', 'PGTZ')
    ENV.update('TZ' => process, 'PGTZ' => server)
    yield
  ensure
    %w[TZ PGTZ].each { |name| ENV[name] = was[name] }
  end

  after do
    reset_keys.delete
    lockouts.delete
    db.disconnect
  end

  {
    'a process east of a UTC server' => { process: 'Asia/Tokyo', server: 'UTC' },
    'a process west of a UTC server' => { process: 'America/Vancouver', server: 'UTC' },
    'a UTC process and a server east of it' => { process: 'UTC', server: 'Asia/Tokyo' },
    'a UTC process and a server west of it' => { process: 'UTC', server: 'America/Vancouver' },
    'a process and a server in one zone that is not UTC' => { process: 'Asia/Tokyo', server: 'Asia/Tokyo' },
  }.each do |description, zones|
    context "with #{description}" do
      around { |example| with_zones(**zones) { example.run } }

      it 'reads a time that the database wrote as the moment it was written' do
        reset_keys.insert(id: account_id, key: 'k')

        expect(reset_keys.get(:email_last_sent)).to be_within(5).of(Time.now)
      end

      it 'writes a Ruby time as the moment that the database compares with its clock', :aggregate_failures do
        reset_keys.insert(id: account_id, key: 'k', deadline: Time.now + 60)
        expect(reset_keys.where { deadline > Sequel::CURRENT_TIMESTAMP }.count).to eq(1)

        reset_keys.update(deadline: Time.now - 60)
        expect(reset_keys.where { deadline > Sequel::CURRENT_TIMESTAMP }.count).to eq(0)
      end

      it 'refuses a second reset mail for five minutes, and no longer', :aggregate_failures do
        reset_keys.insert(id: account_id, key: 'k')
        expect(rodauth.send(:reset_password_email_recently_sent?)).to be(true)

        reset_keys.update(email_last_sent: Sequel.date_sub(Sequel::CURRENT_TIMESTAMP, minutes: 6))
        expect(rodauth.send(:reset_password_email_recently_sent?)).to be(false)
      end

      it 'ends a lockout at its deadline', :aggregate_failures do
        lockouts.insert(id: account_id, key: 'k', deadline: Sequel.date_add(Sequel::CURRENT_TIMESTAMP, minutes: 5))
        expect(rodauth.send(:locked_out?)).to be(true)

        lockouts.update(deadline: Sequel.date_sub(Sequel::CURRENT_TIMESTAMP, minutes: 5))
        expect(rodauth.send(:locked_out?)).to be(false)
      end
    end
  end

  it 'sets the zone on every connection of the pool, and on one without a logger', :aggregate_failures do
    with_zones(process: 'Asia/Tokyo', server: 'Asia/Tokyo') do
      zone  = ->(conn) { conn.get(Sequel.lit("current_setting('TimeZone')")) }
      zones = db.synchronize { [zone.call(db), Thread.new { zone.call(db) }.value] }
      plain = Auth::DatabaseConnection.open(url) # rake auth:migrate

      expect(zones).to eq(%w[UTC UTC])
      expect(zone.call(plain)).to eq('UTC')
    ensure
      plain&.disconnect
    end
  end
end
