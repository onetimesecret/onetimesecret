# apps/web/auth/spec/config/features/account_management_spec.rb
#
# frozen_string_literal: true

# next_action and the success text in the create-account JSON response,
# with the verify_account feature LOADED.
#
# The integration lanes only see the verification-off answer:
# etc/defaults/auth.defaults.yaml turns verify_account off under
# RACK_ENV=test, so 'verify_email' and verify_account's email-sent notice
# are unreachable there. This builds a Rodauth app with the feature on and
# applies the production response block.
#
# Reference: apps/web/auth/config/features/account_management.rb

require_relative '../../spec_helper'

# Namespace shim (the pattern of
# spec/config/overrides/account_enumeration_duplicate_signup_spec.rb): the
# feature file reopens Auth::Config without booting the app.
module Auth; end
Auth.const_set(:Config, Class.new(Rodauth::Auth)) unless defined?(Auth::Config)

require_relative '../../../config/features/account_management'

RSpec.describe Auth::Config::Features::AccountManagement, '.configure_create_account_response' do
  include Rack::Test::Methods

  let(:db) { create_test_database }
  let(:password) { 'Next-Action1234!xyz' }
  let(:email_sent_notice) { 'An email has been sent to you with a link to verify your account' }
  let(:created_notice) { 'Your account has been created' }

  # opens_account stands in for the invite signup, whose after_create_account
  # opens the account (config/hooks/account.rb). No signup is logged in, as in
  # production (config/features/account_management.rb).
  def build_app(extra_features:, opens_account: false)
    app = create_rodauth_app(db: db, features: [:base, :json, :create_account, *extra_features]) do
      only_json? true
      require_login_confirmation? false
      require_password_confirmation? false
      create_account_autologin? false

      if extra_features.include?(:verify_account)
        verify_account_set_password? false
        send_verify_account_email { nil }
      end

      if opens_account
        after_create_account { update_account(account_status_column => account_open_status_value) }
      end

      Auth::Config::Features::AccountManagement.configure_create_account_response(self)
    end
    app.plugin :json_parser, content_type_regexp: %r{\Aapplication/json\b}i # the helper app has no body parser
    app
  end

  def sign_up(email)
    header 'Content-Type', 'application/json'
    header 'Accept', 'application/json'
    post '/create-account', JSON.generate(login: email, password: password)
    [last_response.status, JSON.parse(last_response.body)]
  end

  def status_id_for(email)
    db[:accounts].where(email: email).get(:status_id)
  end

  context 'with verify_account loaded' do
    let(:app) { build_app(extra_features: [:verify_account]) }

    it 'answers verify_email and the email-sent notice for a new account, which starts unverified', :aggregate_failures do
      status, body = sign_up('new@example.com')

      expect(status).to eq(200), body.inspect
      expect(body).to include('success' => email_sent_notice, 'next_action' => 'verify_email')
      expect(status_id_for('new@example.com')).to eq(AuthTestConstants::STATUS_UNVERIFIED)
    end
  end

  context 'with verify_account loaded and the account opened at signup (the invite shape)' do
    let(:app) { build_app(extra_features: [:verify_account], opens_account: true) }

    # No email goes out for this account, so the notice must not say one did.
    it 'answers sign_in and the account-created notice, not verify_email', :aggregate_failures do
      status, body = sign_up('invitee@example.com')

      expect(status).to eq(200), body.inspect
      expect(body).to include('success' => created_notice, 'next_action' => 'sign_in')
      expect(status_id_for('invitee@example.com')).to eq(AuthTestConstants::STATUS_VERIFIED)
    end
  end

  context 'without verify_account' do
    let(:app) { build_app(extra_features: []) }

    it 'answers sign_in and the account-created notice (Rodauth default)', :aggregate_failures do
      status, body = sign_up('open@example.com')

      expect(status).to eq(200), body.inspect
      expect(body).to include('success' => created_notice, 'next_action' => 'sign_in')
    end
  end
end

# SEC-B08: send_verify_account_email reads invite_token through this helper.
# `strip` raises on a String with invalid encoding, and on verify-account-resend
# that read runs only for an unverified account with a key row, so the 500 told
# that account apart from a missing login. Such a token reads as absent.
RSpec.describe Auth::Config::Features::AccountManagement, '.invite_token_param' do
  it 'strips a valid token' do
    expect(described_class.invite_token_param("  tok_123\n")).to eq('tok_123')
  end

  it 'reads an absent, non-String or invalid-encoding token as empty, without raising', :aggregate_failures do
    invalid = (+"\xFF").force_encoding(Encoding::UTF_8)

    expect(described_class.invite_token_param(nil)).to eq('')
    expect(described_class.invite_token_param(%w[a b])).to eq('')
    expect(described_class.invite_token_param(invalid)).to eq('')
  end
end

# Review finding R5-17: before_create_account, create_account_set_password?
# and send_verify_account_email each decide whether a sign-up is a valid
# invitation sign-up. They ask this one rule, and one request reads the
# invitation once, so the three cannot disagree within it.
RSpec.describe Auth::Config::Features::AccountManagement, 'invitation sign-up rule' do
  let(:invited_email) { 'Invitee@Example.com' }

  def invitation(pending: true, expired: false)
    double('invitation', pending?: pending, expired?: expired, invited_email: invited_email)
  end

  before do
    stub_const('Onetime::OrganizationMembership', Class.new) unless defined?(Onetime::OrganizationMembership)
  end

  def found(record)
    allow(Onetime::OrganizationMembership).to receive(:find_by_token).with('tok').and_return(record)
  end

  describe '.invite_signup' do
    it 'is valid for a pending, unexpired invitation to the same address, compared normalized', :aggregate_failures do
      record = invitation
      found(record)

      check = described_class.invite_signup('tok', 'invitee@example.com')

      expect(check.valid?).to be(true)
      expect(check.invalid_reason).to be_nil
      expect(check.invitation).to be(record)
    end

    it 'names why a sign-up is not one, in the order the three callers checked', :aggregate_failures do
      found(nil)
      expect(described_class.invite_signup('tok', 'invitee@example.com').invalid_reason).to eq('token_not_found')

      found(invitation(pending: false, expired: true))
      expect(described_class.invite_signup('tok', 'other@example.com').invalid_reason).to eq('not_pending')

      found(invitation(expired: true))
      expect(described_class.invite_signup('tok', 'other@example.com').invalid_reason).to eq('expired')

      found(invitation)
      check = described_class.invite_signup('tok', 'other@example.com')
      expect(check.invalid_reason).to eq('email_mismatch')
      expect(check.valid?).to be(false)
    end
  end

  describe 'InviteSignupRule#invite_signup_for' do
    let(:request_scope) { Class.new { include Auth::Config::Features::AccountManagement::InviteSignupRule } }

    it 'reads the invitation once per token and address in a request', :aggregate_failures do
      found(invitation)
      rodauth = request_scope.new

      first  = rodauth.invite_signup_for('tok', 'invitee@example.com')
      second = rodauth.invite_signup_for('tok', 'INVITEE@example.com')

      expect(second).to be(first)
      expect(Onetime::OrganizationMembership).to have_received(:find_by_token).once
    end

    it 'does not carry an answer over to another request or another address', :aggregate_failures do
      found(invitation)

      expect(request_scope.new.invite_signup_for('tok', 'invitee@example.com').valid?).to be(true)
      other = request_scope.new
      expect(other.invite_signup_for('tok', 'other@example.com').valid?).to be(false)
      expect(other.invite_signup_for('tok', 'invitee@example.com').valid?).to be(true)
      expect(Onetime::OrganizationMembership).to have_received(:find_by_token).exactly(3).times
    end
  end
end
