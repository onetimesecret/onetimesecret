# apps/web/auth/spec/integration/full/authdb_time_zone_postgres_spec.rb
#
# frozen_string_literal: true

# The authdb's timestamp columns have no zone, so a value is right only when
# the PostgreSQL session that writes it and the Ruby process that reads it
# agree on one. Auth::DatabaseConnection.open reads a server in UTC as UTC,
# whatever zone the process has. Without that, Rodauth read `email_last_sent`
# and the lockout deadline off by the difference between the two zones: the
# pause between two reset mails was skipped or lasted for hours, and a lockout
# ended early or late. A server in another zone is left as it is, and a
# difference is logged.
#
# TZ is the process's zone. PGTZ is what libpq asks the server for when a
# connection opens; here it stands in for the server's own TimeZone setting.
#
# RUN (always via the lane runner — see AGENTS.md):
#   tests/lanes/run full-pg --only apps/web/auth/spec/integration/full/authdb_time_zone_postgres_spec.rb

require 'logger'
require 'rotp'
require 'stringio'

require_relative '../../spec_helper'

RSpec.describe 'Time zone of an authdb connection on PostgreSQL', :full_auth_mode, :postgres_database, type: :integration do
  let(:url)        { ENV.fetch('AUTH_DATABASE_URL') }
  let(:log)        { StringIO.new }
  let(:logger)     { Logger.new(log).tap { |l| l.define_singleton_method(:trace) { |*| nil } } }
  let(:db)         { Auth::Database.connect(url, logger: logger) }
  let(:email)      { "authdb-time-zone-#{SecureRandom.hex(8)}@example.com" }
  let(:account_id) { create_verified_account(db: setup_db, email: email)[:id] }
  let(:reset_keys) { db[:account_password_reset_keys].where(id: account_id) }
  let(:lockouts)   { db[:account_lockouts].where(id: account_id) }

  let(:app) { create_rodauth_app(db: db, features: [:base, :login, :logout, :reset_password, :lockout]) }

  let(:rodauth) { new_rodauth(app) }

  def new_rodauth(app)
    env     = { 'REQUEST_METHOD' => 'GET', 'PATH_INFO' => '/', 'rack.input' => StringIO.new, 'rack.session' => {} }
    request = Roda::RodaRequest.new(app.new(env), env)
    app.rodauth.new(request.scope).tap do |r|
      r.account_from_login(email)
      r.session[r.session_key] = account_id
    end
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
    'a server whose name for UTC is Etc/UTC' => { process: 'Asia/Tokyo', server: 'Etc/UTC' },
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

  def stored_wall_clock(dataset, column)
    dataset.get(Sequel.cast(column, String))
  end

  context 'with a server that is not in UTC' do
    it 'leaves the session and the stored times as they are' do
      with_zones(process: 'Asia/Tokyo', server: 'Asia/Tokyo') do
        reset_keys.insert(id: account_id, key: 'k')

        expect(db.get(Sequel.function(:current_setting, 'TimeZone'))).to eq('Asia/Tokyo')
        expect(stored_wall_clock(reset_keys, :email_last_sent)).to start_with(Time.now.strftime('%Y-%m-%d %H:'))
        expect(log.string).to be_empty
      end
    end

    it 'logs a difference from the zone of the process', :aggregate_failures do
      with_zones(process: 'UTC', server: 'Asia/Tokyo') { db.test_connection }

      expect(log.string).to include('WARN').and include('(Asia/Tokyo)').and include('540 minutes apart in January and 540 in July')
    end

    it 'logs a difference that only half of the year has' do
      with_zones(process: 'UTC', server: 'Europe/London') { db.test_connection }

      expect(log.string).to include('0 minutes apart in January and 60 in July')
    end

    it 'does not take a zone with summer time for UTC' do
      with_zones(process: 'UTC', server: 'Europe/London') { expect(db.timezone).not_to eq(:utc) }
    end
  end

  it 'reads a UTC server as UTC without a logger too' do
    with_zones(process: 'Asia/Tokyo', server: 'UTC') do
      plain = Auth::DatabaseConnection.open(url) # rake auth:migrate

      expect(plain.timezone).to eq(:utc)
    ensure
      plain&.disconnect
    end
  end

  # An earlier version stored last_use in the zone of the process.
  describe 'the last use of an authenticator code from before the upgrade' do
    let(:otp_keys) { db[:account_otp_keys].where(id: account_id) }
    let(:app) do
      create_rodauth_app(db: db, features: [:base, :login, :logout]) { Auth::Config::Features::MFA.configure(self) }
    end

    before(:all) { boot_onetime_app }

    after { otp_keys.delete }

    def store_as_before(time)
      old = Sequel.connect(url)
      old[:account_otp_keys].insert(id: account_id, key: ROTP::Base32.random, last_use: time)
    ensure
      old&.disconnect
    end

    # The start of the current 30-second time step, which is what a code that
    # was used just now leaves in last_use.
    let(:this_step) { Time.at(Time.now.to_i / 30 * 30) }

    %w[Asia/Tokyo America/Vancouver UTC].each do |zone|
      context "with a process in #{zone} and a UTC server" do
        around { |example| with_zones(process: zone, server: 'UTC') { example.run } }

        it 'accepts a new code', :aggregate_failures do
          store_as_before(this_step - 300)

          expect(rodauth.otp_valid_code?(rodauth.send(:otp).now)).to be(true)
          expect(rodauth.otp_update_last_use).to be(true)
        end

        it 'refuses the code that was used, and accepts the next one', :aggregate_failures do
          store_as_before(this_step)

          expect(rodauth.otp_valid_code?(rodauth.send(:otp).at(this_step))).to be(false)
          expect(otp_keys.get(:last_use)).to eq(this_step)
          expect(rodauth.otp_valid_code?(rodauth.send(:otp).at(this_step + 30))).to be(true)
        end

        it 'does not change a time of last use that this version stored' do
          otp_keys.insert(id: account_id, key: ROTP::Base32.random, last_use: this_step - 300)

          expect { rodauth.otp_valid_code?('000000') }.not_to(change { otp_keys.get(:last_use) })
        end
      end
    end

    context 'with a process in Asia/Tokyo and a UTC server' do
      around { |example| with_zones(process: 'Asia/Tokyo', server: 'UTC') { example.run } }

      # Another host's clock (one minute), or a clock that was wrong (20 hours).
      [60, 20 * 3600].each do |seconds|
        it "leaves a time that is #{seconds} seconds ahead for another reason alone" do
          ahead = this_step + 30 + seconds
          otp_keys.insert(id: account_id, key: ROTP::Base32.random, last_use: ahead)
          rodauth.otp_valid_code?(rodauth.send(:otp).now)

          expect(otp_keys.get(:last_use)).to eq(ahead)
        end
      end
    end

    it 'reads a time from before the upgrade in the last minutes in which it is ahead' do
      with_zones(process: 'Asia/Tokyo', server: 'UTC') do
        store_as_before(this_step - (9 * 3600) + 180)

        expect(rodauth.otp_valid_code?(rodauth.send(:otp).now)).to be(true)
      end
    end

    it 'leaves a time that is ten minutes old in the zone of the process alone' do
      with_zones(process: 'America/Vancouver', server: 'UTC') do
        stored = this_step + Time.now.utc_offset - 600
        otp_keys.insert(id: account_id, key: ROTP::Base32.random, last_use: stored)
        rodauth.otp_valid_code?(rodauth.send(:otp).now)

        expect(otp_keys.get(:last_use)).to eq(stored)
      end
    end

    it 'leaves a time that is ahead alone on a server that is not in UTC' do
      with_zones(process: 'Asia/Tokyo', server: 'Asia/Tokyo') do
        ahead = this_step + (9 * 3600)
        otp_keys.insert(id: account_id, key: ROTP::Base32.random, last_use: ahead)
        rodauth.otp_valid_code?(rodauth.send(:otp).now)

        expect(otp_keys.get(:last_use)).to eq(ahead)
      end
    end
  end
end
