# apps/web/auth/spec/integration/full/omniauth_identity_length_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# An identity provider chooses the email address and the uid that it sends, and
# on a custom domain the organization chooses the provider. Neither column has
# a length limit, so the callback refuses a value that is too long before it
# stores a new account, a new identity or a pending link. An identity that is
# already stored keeps signing in.
#
# Driven through the real callback. Run with full-sqlite or full-pg-agnostic.
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/oauth_flow_helper'

RSpec.describe 'Length of the values an SSO sign-in stores', :oauth_flow, type: :integration do
  include Rack::Test::Methods
  include_context 'domains enabled'

  before(:all) { boot_onetime_app }

  let(:run_id) { SecureRandom.hex(6) }
  let(:host) { "length-#{run_id}.tenant.example.com" }
  let(:email) { "person-#{run_id}@#{host}" }
  let(:uid_max) { Auth::Config::Features::OmniAuth::IDENTITY_UID_MAX_BYTES }
  let(:email_max) { Onetime::SignupValidation::MAX_EMAIL_BYTES }
  let(:accounts) { auth_db[:accounts] }
  let(:identities) { auth_db[:account_identities] }

  before do
    configure_allowed_domains(nil)
    allow(Auth::Logging).to receive(:log_auth_event).and_call_original
  end

  after do
    teardown_mock_auth
    cleanup_oauth_test_fixtures
    clear_auth_database
  end

  # A uid of exactly `bytes` bytes, unique to the example.
  def uid_of(bytes)
    "sub-#{run_id}-".ljust(bytes, 'x')
  end

  # An address of exactly `bytes` bytes below the tenant's domain.
  def email_of(bytes)
    "#{'p' * (bytes - host.bytesize - 1)}@#{host}"
  end

  def sso_callback(email:, uid:, on: nil, mail: nil)
    setup_mock_auth(email: email, uid: uid)
    OmniAuth.config.mock_auth[:oidc].extra.raw_info['mail'] = mail if mail
    if on
      clear_body_headers
      header 'Host', on
      post '/auth/sso/oidc'
      expect(last_response.status).to eq(302), last_response.body
    end
    clear_body_headers
    header 'Host', on if on
    post '/auth/sso/oidc/callback'
    expect(last_response.status).to eq(302), last_response.body
  end

  def expect_nothing_stored(code)
    expect(last_response.location.to_s).to end_with("/signin?auth_error=#{code}")
    expect(last_request.env['rack.session']['account_id']).to be_nil
    expect(accounts.count).to eq(@accounts_before)
    expect(identities.count).to eq(@identities_before)
  end

  def remember_counts
    @accounts_before   = accounts.count
    @identities_before = identities.count
  end

  describe 'a first sign-in on a custom domain' do
    let!(:tenant) { setup_oauth_test_domain(host) }

    def last_failure_code
      Onetime::CustomDomain::SsoSigninOutcome.find_by_domain_id(tenant[:domain].identifier)&.last_failure_code
    end

    it 'refuses an address that is longer than an account can have', :aggregate_failures do
      remember_counts
      sso_callback(email: email_of(email_max + 1), uid: uid_of(40), on: host)

      expect_nothing_stored('invalid_email')
      expect(last_failure_code).to eq('invalid_email')
    end

    # The longest text that a helper for addresses got.
    def longest_text_worked_on
      longest = 0
      [:obscure_email, :canonical_email, :normalize_email, :fold_stable_email?].each do |name|
        allow(OT::Utils).to receive(name).and_wrap_original do |original, text|
          longest = [longest, text.to_s.bytesize].max
          original.call(text)
        end
      end
      yield
      longest
    end

    # A long run of dots makes the pattern that masks addresses in a log line
    # slow, and the creation guard logs inside the write transaction.
    let(:slow_address) { "#{'a.' * 10_000} @#{host}" }

    it 'never works on the text of a very long address', :aggregate_failures do
      remember_counts
      longest = longest_text_worked_on { sso_callback(email: slow_address, uid: uid_of(40), on: host) }

      expect_nothing_stored('invalid_email')
      expect(longest).to be_between(1, email_max)
      expect(Auth::Logging).to have_received(:log_auth_event).with(
        :omniauth_invalid_email, hash_including(email: "[address of #{20_002 + host.bytesize} bytes]")
      )
    end

    [
      ['a list', ->(text) { [text] }],
      ['an object', ->(text) { { 'value' => text } }],
    ].each do |label, wrap|
      it "never works on the text of #{label} in place of an address", :aggregate_failures do
        remember_counts
        longest = longest_text_worked_on do
          sso_callback(email: wrap.call(slow_address), uid: uid_of(40), on: host)
        end

        expect_nothing_stored('invalid_email')
        expect(longest).to be_between(1, email_max)
      end

      it "never works on the text of #{label} in the mail field", :aggregate_failures do
        remember_counts
        longest = longest_text_worked_on do
          sso_callback(email: nil, uid: uid_of(40), on: host, mail: wrap.call(slow_address))
        end

        expect_nothing_stored('invalid_email')
        expect(longest).to be_between(1, email_max)
      end
    end

    # String#strip removes NUL, so a check of a stripped copy would pass.
    it 'measures the address as the provider sent it', :aggregate_failures do
      remember_counts
      sso_callback(email: "#{email}#{"\0" * 300}", uid: uid_of(40), on: host)

      expect_nothing_stored('invalid_email')
    end

    it 'accepts a short address with spaces around it', :aggregate_failures do
      sso_callback(email: "#{' ' * 300}#{email}#{' ' * 300}", uid: uid_of(40), on: host)

      expect(last_response.location.to_s).not_to include('auth_error=')
      expect(accounts.where(email: email).count).to eq(1)
    end

    it 'refuses a uid that is too long and logs only its start and its size', :aggregate_failures do
      remember_counts
      sso_callback(email: email, uid: uid_of(uid_max + 1), on: host)

      expect_nothing_stored('sso_failed')
      expect(last_failure_code).to eq('sso_failed')
      expect(Auth::Logging).to have_received(:log_auth_event).with(
        :omniauth_identity_key_too_long_refused, hash_including(uid_bytes: uid_max + 1, surface: 'tenant')
      )
      expect(Auth::Logging).to have_received(:log_auth_event).with(
        :omniauth_callback_start, hash_including(uid: uid_of(255))
      )
    end

    it 'refuses an issuer that is too long', :aggregate_failures do
      too_long      = Auth::Config::Features::OmniAuth::IDENTITY_ISSUER_MAX_BYTES + 1
      config        = tenant[:sso_config]
      config.issuer = "https://#{host}/".ljust(too_long, 'i')
      config.save
      remember_counts
      sso_callback(email: email, uid: uid_of(40), on: host)

      expect_nothing_stored('sso_failed')
      expect(Auth::Logging).to have_received(:log_auth_event).with(
        :omniauth_identity_key_too_long_refused, hash_including(issuer_bytes: too_long)
      )
    end

    it 'creates the account at the longest address and uid', :aggregate_failures do
      longest = email_of(email_max)
      sso_callback(email: longest, uid: uid_of(uid_max), on: host)

      expect(last_response.location.to_s).not_to include('auth_error=')
      account_id = accounts.where(email: longest).get(:id)
      expect(account_id).not_to be_nil
      expect(identities.where(uid: uid_of(uid_max)).get(:account_id)).to eq(account_id)
    end
  end

  describe 'install-wide SSO' do
    before { enable_platform_fallback }

    let(:email) { "person-#{run_id}@company.example.com" }

    it 'mints no pending link for an existing account when the uid is too long', :aggregate_failures do
      seed_account_with_password(email)
      remember_counts
      expect(Onetime::SsoLinkChallenge).not_to receive(:issue)
      sso_callback(email: email, uid: uid_of(uid_max + 1))

      expect_nothing_stored('sso_failed')
    end

    # The uid is stored after a first sign-in, so the row shows the key that
    # this install resolves. Then it is replaced by one from before the limit.
    it 'keeps an identity working that was stored before the limit', :aggregate_failures do
      sso_callback(email: email, uid: uid_of(40))
      account_id = accounts.where(email: email).get(:id)
      identities.where(uid: uid_of(40)).update(uid: uid_of(uid_max + 1))

      clear_cookies
      sso_callback(email: email, uid: uid_of(uid_max + 1))

      expect(last_response.location.to_s).not_to include('auth_error=')
      expect(last_request.env['rack.session']['account_id']).to eq(account_id)
    end

    def connect(uid)
      csrf_login(email)
      setup_mock_auth(email: email, uid: uid)
      clear_body_headers
      post '/auth/sso/oidc', { connect: '1' }
      expect(last_response.status).to eq(302), last_response.body
      clear_body_headers
      post '/auth/sso/oidc/callback'
    end

    it 'connects an identity again that the account has from before the limit', :aggregate_failures do
      seed_account_with_password(email)
      connect(uid_of(40))
      identities.where(uid: uid_of(40)).update(uid: uid_of(uid_max + 1))
      clear_cookies

      connect(uid_of(uid_max + 1))

      expect(last_response.location.to_s).not_to include('auth_error=')
      expect(identities.where(uid: uid_of(uid_max + 1)).count).to eq(1)
    end

    it 'does not connect an identity with a uid that is too long', :aggregate_failures do
      seed_account_with_password(email)
      connect(uid_of(uid_max + 1))

      expect(last_response.location.to_s).to include('auth_error=identity_connect_conflict')
      expect(identities.where(uid: uid_of(uid_max + 1)).count).to eq(0)
      expect(Auth::Logging).to have_received(:log_auth_event).with(
        :omniauth_identity_connect_refused, hash_including(reason: 'identity_key_too_long')
      )
    end
  end
end
