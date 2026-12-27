# apps/web/auth/spec/integration/full/unlock_account_session_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration — redeeming an unlock key opens no session
# =============================================================================
#
# The lockout feature is enabled (config/features/lockout.rb, default on), so
# in full mode a locked account can request an unlock mail and redeem the key
# in it at POST /auth/unlock-account. Stock Rodauth then logs the account in
# (unlock_account_autologin? true) and asks for no password
# (unlock_account_requires_password? false): the mailbox alone becomes a
# sign-in method, whatever credentials the account has and whatever methods
# the host permits.
#
# This deployment turns the autologin off. The key lifts the lockout and
# opens no session, and the account holder signs in the usual way afterwards.
#
# The sibling example for a host restricted to one sign-in method is in
# restrict_to_enforcement_spec.rb ("a host restricted to sso").
#
# REQUIREMENTS:
# - Valkey running on port 2163: pnpm run test:database:start
# - AUTH_DATABASE_URL set (SQLite or PostgreSQL)
# - AUTHENTICATION_MODE=full
#
# RUN:
#   tests/lanes/run full-sqlite --only \
#     apps/web/auth/spec/integration/full/unlock_account_session_spec.rb
#
# =============================================================================

require_relative '../../spec_helper'
require 'rack/test'

RSpec.describe 'Unlock-account redemption opens no session', type: :integration do
  include Rack::Test::Methods
  include UnlockAccountHelper

  before(:all) do
    boot_onetime_app
  end

  before do
    unless defined?(Auth::Database) && Auth::Database.connection
      skip 'Auth database not configured (run with AUTH_DATABASE_URL set)'
    end
    skip 'lockout feature not enabled in this lane' unless Auth::Config.route_hash.key?('/unlock-account')

    clear_cookies
    capture_auth_emails
  end

  # Redeem a real emailed key for a locked account, in the browser session
  # that requested it.
  def redeem_unlock_key(email)
    csrf_json_post('/auth/unlock-account', key: emailed_unlock_key(email))
  end

  # The Rodauth account id in the Rack session of the last request, if any.
  # `account_id` is the session key Rodauth authorizes from (config/base.rb).
  def session_account_id
    last_request.env['rack.session'].to_h['account_id']
  end

  # /auth/account is a login-required route Rodauth serves to an autologin
  # session (session_recheck.rb, "Autologin sessions").
  def read_account
    clear_body_headers
    get '/auth/account', {}, 'HTTP_ACCEPT' => 'application/json'
    last_response
  end

  describe 'an account whose only credential is a passkey' do
    let(:email) { unique_test_email('unlock-passkey') }
    let(:account_id) do
      seed_existing_account(email).tap do |id|
        auth_db[:account_webauthn_keys].insert(
          account_id: id, webauthn_id: "passkey-#{id}", public_key: 'pk', sign_count: 0,
        )
      end
    end

    before { lock_account(account_id) }

    it 'lifts the lockout' do
      response = redeem_unlock_key(email)

      expect(response.status).to eq(200), response.body
      expect(JSON.parse(response.body)['success']).to match(/unlocked/i)
      expect(locked_out?(account_id)).to be(false)
    end

    it 'does not sign the account in' do
      response = redeem_unlock_key(email)

      expect(response.status).to eq(200), response.body
      expect(session_account_id).to be_nil
      expect(read_account.status).to eq(401)
      expect(last_response.body).not_to include(email)
    end
  end

  describe 'an account with a password' do
    let(:email) { unique_test_email('unlock-password') }
    let(:account_id) { seed_account_with_password(email) }

    before { lock_account(account_id) }

    it 'does not sign the account in, and the password signs in afterwards' do
      response = redeem_unlock_key(email)

      expect(response.status).to eq(200), response.body
      expect(locked_out?(account_id)).to be(false)
      expect(session_account_id).to be_nil
      expect(read_account.status).to eq(401)

      csrf_login(email)
      expect(session_account_id).to eq(account_id)
    end
  end

  describe 'a key that does not match' do
    let(:email) { unique_test_email('unlock-wrong-key') }
    let(:account_id) { seed_account_with_password(email) }

    before { lock_account(account_id) }

    it 'leaves the account locked and opens no session' do
      key      = emailed_unlock_key(email)
      response = csrf_json_post('/auth/unlock-account', key: "#{key}x")

      expect(response.status).to eq(401), response.body
      expect(locked_out?(account_id)).to be(true)
      expect(session_account_id).to be_nil
    end
  end
end
