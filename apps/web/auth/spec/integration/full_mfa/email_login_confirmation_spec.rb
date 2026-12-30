# apps/web/auth/spec/integration/full_mfa/email_login_confirmation_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode, full-mfa lane)
# =============================================================================
#
# A sign-in link signs in directly only in the browser that requested it. In
# any other browser POST /auth/email-login answers 409 with the account's
# address until the request carries `confirm`, and the route requires the CSRF
# token (apps/web/auth/config/hooks/email_auth.rb).
#
# WHY THIS LANE: only full-mfa boots with AUTH_EMAIL_AUTH_ENABLED=true; see
# magic_link_session_rotation_spec.rb.
#
# RUN:
#   tests/lanes/run full-mfa \
#     --only apps/web/auth/spec/integration/full_mfa/email_login_confirmation_spec.rb
# =============================================================================

ENV['AUTH_EMAIL_AUTH_ENABLED'] = 'true'

require_relative '../../spec_helper'
require_relative '../../support/mfa_flow_helper'

RSpec.describe 'Sign-in link confirmation', :full_auth_mode, type: :integration do
  include MfaFlowHelper

  before(:all) do
    next if Auth::Config.method_defined?(:email_auth_route)

    raise 'Rodauth email_auth feature not loaded — run via `tests/lanes/run full-mfa`'
  end

  let(:delivered) { [] }
  let(:email) { unique_test_email('link-confirm') }
  let!(:account_id) { seed_existing_account(email) }

  before do
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw) do |mail, **_kwargs|
      delivered << mail
      true
    end
  end

  # Requests a link in the current browser and returns the emailed key.
  def request_key(login = email)
    csrf_json_post('/auth/email-login-request', login: login)
    expect(last_response.status).to eq(200), last_response.body
    emailed_key
  end

  def emailed_key
    expect(delivered).not_to be_empty
    link = delivered.last[:body].to_s[%r{https?://\S+?/email-login\?key=[^\s"<]+}]
    Rack::Utils.parse_query(URI.parse(link).query).fetch('key')
  end

  # The next request comes from a browser with no cookies.
  def switch_browser!
    clear_cookies
  end

  def signed_in?
    clear_body_headers
    get '/api/account/', {}, { 'HTTP_ACCEPT' => 'application/json' }
    last_response.status == 200
  end

  def expect_confirmation_required(login)
    expect(last_response.status).to eq(409), last_response.body
    expect(json_body).to include('reason' => 'email_auth_confirmation_required', 'email' => login)
    expect(json_body).to have_key('error')
    expect(signed_in?).to be(false)
  end

  it 'signs in directly in the browser that requested the link' do
    key = request_key(email.upcase)

    csrf_json_post('/auth/email-login', key: key)

    expect(last_response.status).to eq(200), last_response.body
    expect(signed_in?).to be(true)
  end

  # POST /auth/login without a password mails a link to a passwordless account.
  it 'signs in directly when the login route sent the link', :aggregate_failures do
    csrf_json_post('/auth/login', login: email)

    csrf_json_post('/auth/email-login', key: emailed_key)

    expect(last_response.status).to eq(200), last_response.body
    expect(signed_in?).to be(true)
  end

  it 'asks another browser to confirm, then signs in with the same key', :aggregate_failures do
    key = request_key
    switch_browser!

    csrf_json_post('/auth/email-login', key: key)
    expect_confirmation_required(email)

    csrf_json_post('/auth/email-login', key: key, confirm: true)
    expect(last_response.status).to eq(200), last_response.body
    expect(signed_in?).to be(true)
  end

  it 'asks a browser that requested a link for a different login' do
    key = request_key
    switch_browser!
    csrf_json_post('/auth/email-login-request', login: unique_test_email('link-confirm-other'))

    csrf_json_post('/auth/email-login', key: key)

    expect_confirmation_required(email)
  end

  it 'does not take another value for the confirmation' do
    key = request_key
    switch_browser!

    csrf_json_post('/auth/email-login', key: key, confirm: false)

    expect_confirmation_required(email)
  end

  it 'answers an unknown key with the invalid-key error, not a confirmation', :aggregate_failures do
    switch_browser!

    csrf_json_post('/auth/email-login', key: "#{account_id}_not-the-key")

    expect(last_response.status).to eq(401)
    expect(json_body).not_to include('reason', 'email')
  end

  it 'refuses a post without the CSRF token and leaves the key usable', :aggregate_failures do
    key = request_key
    switch_browser!

    clear_body_headers
    post '/auth/email-login',
      JSON.generate(key: key, confirm: true),
      { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
    expect(last_response.status).to eq(403)
    expect(signed_in?).to be(false)

    csrf_json_post('/auth/email-login', key: key, confirm: true)
    expect(last_response.status).to eq(200), last_response.body
  end
end
