# apps/web/auth/spec/integration/full/regenerate_recovery_codes_on_postgres_spec.rb
#
# frozen_string_literal: true

# Two requests for new recovery codes at the same moment leave one set, the
# later one. Only PostgreSQL can show this: SQLite runs the transactions one
# at a time. The other examples are in
# integration/full_mfa/regenerate_recovery_codes_spec.rb.
#
# The full-pg lane starts the app without the MFA features, so this builds a
# small app from the production modules, as mfa_awaiting_flag_clear_spec.rb
# does.
#
# Run: tests/lanes/run full-pg --only apps/web/auth/spec/integration/full/regenerate_recovery_codes_on_postgres_spec.rb

require_relative '../../spec_helper'
require 'rack/test'
require 'rotp'

RSpec.describe 'New recovery codes replace the old ones, on PostgreSQL',
  :postgres_database, type: :integration do
  include Rack::Test::Methods

  before(:all) { boot_onetime_app }

  let(:db) { test_db }
  let(:password) { AuthTestConstants::TEST_PASSWORD }
  let(:email) { "new-recovery-codes-#{SecureRandom.hex(6)}@example.com" }
  let(:account_id) do
    id = db[:accounts].insert(email: email, status_id: AuthTestConstants::STATUS_VERIFIED)
    db[:account_password_hashes].insert(id: id, password_hash: BCrypt::Password.create(password, cost: 4))
    id
  end

  let(:app) do
    app_db = db

    Class.new(Roda) do
      plugin :sessions, secret: SecureRandom.hex(64)
      plugin :json
      plugin :json_parser, content_type_regexp: %r{\Aapplication/json\b}i
      plugin :halt

      plugin :rodauth do
        db app_db
        enable :base, :json, :login, :logout
        only_json? true
        login_column :email
        hmac_secret SecureRandom.hex(32)

        Auth::Config::Features::MFA.configure(self)
        Auth::Config::Hooks::Login.configure(self)
        Auth::Config::Hooks::MFA.configure(self)
        Auth::Config::Hooks::TwoFactor.configure(self)
      end

      route(&:rodauth)
    end
  end

  before { allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true) }

  def post_json(path, **body)
    post(path, body.to_json, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json')
    JSON.parse(last_response.body)
  end

  def stored_codes
    db[:account_recovery_codes].where(id: account_id).select_order_map(:code)
  end

  # Afterwards the session has both factors.
  def sign_in_and_set_up_authenticator
    post_json('/login', login: email, password: password)
    expect(last_response.status).to eq(200), last_response.body
    setup  = post_json('/otp-setup')
    secret = setup.fetch('otp_setup')
    post_json(
      '/otp-setup',
      otp_setup: secret,
      otp_raw_secret: setup.fetch('otp_raw_secret'),
      otp_code: ROTP::TOTP.new(secret).now,
      password: password,
    )
    expect(last_response.status).to eq(200), last_response.body
  end

  it 'ends the codes that another request is adding at the same moment', :aggregate_failures do
    account_id
    sign_in_and_set_up_authenticator
    old_codes   = stored_codes
    other_codes = Array.new(4) { |i| "other-request-#{i}" }
    expect(old_codes.length).to eq(4)

    # The statements of the other request, held open before its commit while
    # this one runs.
    added = Queue.new
    other = Thread.new do
      db.transaction do
        db[:accounts].where(id: account_id).for_update.get(:id)
        db[:account_recovery_codes].where(id: account_id).delete
        other_codes.each { |code| db[:account_recovery_codes].insert(id: account_id, code: code) }
        added << true
        sleep 0.5
      end
    end
    added.pop

    new_codes = post_json('/recovery-codes', password: password, add: 'true').fetch('codes')
    other.join

    expect(last_response.status).to eq(200), last_response.body
    expect(new_codes.length).to eq(4)
    expect(new_codes & (old_codes + other_codes)).to be_empty
    expect(stored_codes).to match_array(new_codes)
  end
end
