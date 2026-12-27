# apps/web/auth/spec/integration/full/link_sso_session_binding_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# An SSO link challenge answers only to the browser session whose SSO sign-in
# minted it.
#
# An SSO sign-in that finds an existing account with a password is sent to the
# interstitial (/link-sso/:token), where the account's password is entered and
# the IdP identity of the sign-in is bound to the account
# (apps/web/auth/routes/link_sso.rb). The password proves who owns the
# account. The IdP identity belongs to whoever made the SSO round-trip. They
# are one person only in the browser that made the round-trip, so GET and POST
# answer the token there and nowhere else
# (Onetime::SsoLinkChallenge#issued_to?). Otherwise a person who signs in with
# an IdP identity that has somebody else's address could pass the link to that
# account's owner, who would bind the sender's identity with their own
# password.
#
# Each browser is a Rack::Test session with its own cookie jar
# (`with_session`).
#
# RUN:
#   tests/lanes/run full-sqlite \
#     --only apps/web/auth/spec/integration/full/link_sso_session_binding_spec.rb
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/sso_link_flow_helper'

RSpec.describe 'An SSO link challenge answers only to the session that requested it', type: :integration do
  include Rack::Test::Methods
  include SsoLinkFlowHelper

  before(:all) { boot_onetime_app }

  # Trust off: an existing account reaches the interstitial branch instead of
  # being linked by its address.
  before do
    enable_platform_fallback
    allow(Onetime.auth_config).to receive(:trust_email_for_linking?).and_return(false)
  end

  let(:identities) { auth_db[:account_identities] }

  def account_signed_in?
    clear_body_headers
    header 'Accept', 'application/json'
    get '/api/account/'
    last_response.status == 200
  end

  it 'refuses another browser on GET and POST, binds nothing, and still serves its own session', :aggregate_failures do
    email      = unique_test_email('link-sso-bound')
    uid        = "sub-#{SecureRandom.hex(8)}"
    account_id = seed_account_with_password(email)
    allow(Auth::Logging).to receive(:log_auth_event).and_call_original

    begin
      # The browser that makes the SSO round-trip.
      response = sso_callback(email: email, uid: uid)
      skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if response.status == 404
      token = token_from_location(response.location)
      expect(token).not_to be_empty
      initiating_sid = browser_session_id

      # The account's owner opens the same link in their own browser and
      # enters the right password.
      with_session(:account_owner) do
        expect(browser_session_id).not_to eq(initiating_sid)

        context = get_link_context(token)
        expect(context.status).to eq(404), "another session read the challenge: #{context.body}"
        expect(JSON.parse(context.body)['error_code']).to eq('link_expired')

        result = post_link_sso(token: token, password: AuthTestConstants::TEST_PASSWORD)
        expect(result.status).to eq(401), "another session completed the link: #{result.status} #{result.body}"
        expect(JSON.parse(result.body)['error_code']).to eq('link_expired')
        expect(account_signed_in?).to be(false)
      end

      expect(identities.where(provider: 'oidc', uid: uid).count).to eq(0)
      expect(identities.where(account_id: account_id).count).to eq(0)
      expect(Auth::Logging).not_to have_received(:log_auth_event).with(:login_success, anything)
      # Both refusals leave an audit event, without the token.
      expect(Auth::Logging).to have_received(:log_auth_event)
        .with(:omniauth_link_challenge_other_session, hash_including(provider: 'oidc', account_id: account_id.to_s))
        .twice

      # The refusal spent nothing: the session that made the round-trip
      # still reads the challenge and completes the link.
      expect(Onetime::SsoLinkChallenge.load(token)).not_to be_nil
      expect(get_link_context(token).status).to eq(200)

      result = post_link_sso(token: token, password: AuthTestConstants::TEST_PASSWORD)
      expect(result.status).to eq(200), "the initiating session was refused: #{result.status} #{result.body}"
      expect(identities.where(provider: 'oidc', uid: uid).get(:account_id)).to eq(account_id)
    ensure
      teardown_mock_auth
    end
  end

  it 'refuses a browser that has no session' do
    email      = unique_test_email('link-sso-bound-anon')
    account_id = seed_account_with_password(email)
    challenge  = mint_link_challenge(email: email, uid: "sub-#{SecureRandom.hex(8)}", account_id: account_id)

    with_session(:no_cookie) do
      expect(get_link_context(challenge.token).status).to eq(404)
    end
    expect(get_link_context(challenge.token).status).to eq(200)
  end

  it 'does not count wrong passwords from another session against the account', :aggregate_failures do
    email      = unique_test_email('link-sso-bound-limit')
    uid        = "sub-#{SecureRandom.hex(8)}"
    account_id = seed_account_with_password(email)
    challenge  = mint_link_challenge(email: email, uid: uid, account_id: account_id)

    # As many attempts as lock an address out when they are counted.
    with_session(:other_browser) do
      Onetime::Security::LoginRateLimiter::MAX_ATTEMPTS.times do
        result = post_link_sso(token: challenge.token, password: 'wrong-password-entirely')
        expect(result.status).to eq(401)
        expect(JSON.parse(result.body)['error_code']).to eq('link_expired')
      end
    end

    # Not consumed, and the first attempt from the right session is judged
    # as a first attempt: a wrong password is `invalid_password`, not a 429.
    expect(Onetime::SsoLinkChallenge.load(challenge.token)).not_to be_nil
    result = post_link_sso(token: challenge.token, password: 'wrong-password-entirely')
    expect(result.status).to eq(401)
    expect(JSON.parse(result.body)['error_code']).to eq('invalid_password')
    expect(identities.where(account_id: account_id).count).to eq(0)
  end

  it 'refuses a challenge that names no session', :aggregate_failures do
    email      = unique_test_email('link-sso-bound-unnamed')
    uid        = "sub-#{SecureRandom.hex(8)}"
    account_id = seed_account_with_password(email)

    # A record written before challenges were bound to a session.
    challenge                = mint_link_challenge(email: email, uid: uid, account_id: account_id)
    challenge.session_digest = nil
    challenge.save

    expect(get_link_context(challenge.token).status).to eq(404)
    result = post_link_sso(token: challenge.token, password: AuthTestConstants::TEST_PASSWORD)
    expect(result.status).to eq(401)
    expect(JSON.parse(result.body)['error_code']).to eq('link_expired')
    expect(identities.where(account_id: account_id).count).to eq(0)
  end
end
