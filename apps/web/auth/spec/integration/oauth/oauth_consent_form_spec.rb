# apps/web/auth/spec/integration/oauth/oauth_consent_form_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration
# =============================================================================
#
# The browser half of the authorization-code flow: a signed-in account opens
# /auth/authorize, gets the consent form, and submits it.
#
# The other specs in this directory insert oauth_grants rows directly. This one
# posts only the fields that the rendered form contains, through the whole
# middleware stack, because that is all a browser sends. It adds no CSRF header
# and no `shrimp` field of its own.
#
# RUN:
#   tests/lanes/run full-sqlite --only apps/web/auth/spec/integration/oauth/oauth_consent_form_spec.rb
# =============================================================================

require_relative 'oauth_helper'

require 'base64'
require 'digest'
require 'json'
require 'jwt'
require 'nokogiri'

RSpec.describe 'OAuth consent form', :sqlite_database, type: :integration do
  let(:client_id)      { 'onetimesecret-sp-dev' }
  let(:client_secret)  { ENV.fetch('OAUTH_SP_DEV_CLIENT_SECRET') }
  let(:redirect_uri)   { 'http://localhost:3000/auth/sso/local/callback' }
  let(:code_verifier)  { SecureRandom.urlsafe_base64(64).tr('=', '') }
  let(:code_challenge) { Base64.urlsafe_encode64(Digest::SHA256.digest(code_verifier), padding: false) }
  let(:email)          { unique_test_email('oauth-consent') }

  let(:authorize_params) do
    {
      client_id: client_id,
      redirect_uri: redirect_uri,
      response_type: 'code',
      scope: 'openid email',
      state: 'teststate',
      nonce: 'testnonce',
      code_challenge: code_challenge,
      code_challenge_method: 'S256',
    }
  end

  before(:all) { boot_onetime_app }

  before do
    ensure_dev_oauth_client!
    @account_id = seed_account_with_password(email)
    header 'Host', 'localhost:3000'
    csrf_login(email)
  end

  # From here on, send what a browser navigation sends: no JSON, no token header.
  def use_browser_headers
    clear_body_headers
    header 'X-CSRF-Token', nil
    header 'Accept', 'text/html'
    header 'Origin', nil
  end

  # GET the consent page and return [action, fields] with every scope ticked.
  def open_consent_form
    use_browser_headers
    get '/auth/authorize', authorize_params
    expect(last_response.status).to eq(200), "Consent page: #{last_response.status} #{last_response.body[0, 300]}"

    form   = Nokogiri::HTML(last_response.body).at_css('#authorize-form')
    fields = form.css('input[name]').map { |input| [input['name'], input['value']] }
    [form['action'], fields]
  end

  def submit(action, fields)
    use_browser_headers
    header 'Origin', 'http://localhost:3000'
    post action, URI.encode_www_form(fields), 'CONTENT_TYPE' => 'application/x-www-form-urlencoded'
    last_response
  end

  def grants
    auth_db[:oauth_grants].where(account_id: @account_id)
  end

  it 'sends the browser back to the client with a code that /token accepts' do
    response = submit(*open_consent_form)

    expect(response.status).to eq(302), "Consent POST: #{response.status} #{response.body[0, 300]}"
    expect(response.headers['Location']).to start_with("#{redirect_uri}?")
    query = URI.decode_www_form(URI(response.headers['Location']).query).to_h
    expect(query).to include('state' => 'teststate', 'code' => a_string_matching(/\S/))

    clear_cookies
    clear_body_headers
    header 'Accept', 'application/json'
    header 'Authorization', "Basic #{Base64.strict_encode64("#{client_id}:#{client_secret}")}"
    post '/auth/token',
      grant_type: 'authorization_code',
      code: query['code'],
      redirect_uri: redirect_uri,
      code_verifier: code_verifier

    expect(last_response.status).to eq(200), "Token: #{last_response.status} #{last_response.body[0, 300]}"
    expect(json_body).to include('access_token', 'id_token')
    claims, = JWT.decode(json_body['id_token'], nil, false)
    expect(claims).to include('nonce' => 'testnonce')
  end

  it 'reports invalid_scope to the client when no scope is ticked' do
    action, fields = open_consent_form
    response       = submit(action, fields.reject { |name, _| name.start_with?('scope') })

    expect(response.status).to eq(302), "Consent POST: #{response.status} #{response.body[0, 300]}"
    expect(response.headers['Location']).to start_with("#{redirect_uri}?")
    query = URI.decode_www_form(URI(response.headers['Location']).query).to_h
    expect(query).to include('error' => 'invalid_scope', 'state' => 'teststate')
    expect(grants.count).to eq(0)
  end

  it 'refuses the form without its token and creates no grant' do
    action, fields = open_consent_form
    response       = submit(action, fields.reject { |name, _| %w[_csrf shrimp].include?(name) })

    expect(response.status).to eq(403)
    expect(grants.count).to eq(0)
  end

  it 'refuses the form with a token from another session and creates no grant' do
    _, other_fields = open_consent_form
    clear_cookies
    csrf_login(email)
    action, fields  = open_consent_form
    foreign         = other_fields.to_h.slice('_csrf', 'shrimp')
    response        = submit(action, fields.map { |name, value| [name, foreign.fetch(name, value)] })

    expect(response.status).to eq(403)
    expect(grants.count).to eq(0)
  end

  # Rodauth's json feature skips its token check for a JSON request, and the
  # Rack layer exempts this path, so this would otherwise reach the grant.
  it 'refuses a JSON consent POST without a token and creates no grant' do
    use_browser_headers
    post '/auth/authorize',
      JSON.generate(authorize_params.merge(scope: %w[openid email])),
      'CONTENT_TYPE' => 'application/json'

    expect(last_response.status).to eq(403)
    expect(grants.count).to eq(0)
  end

  it 'renders the error page for an unknown client' do
    use_browser_headers
    get '/auth/authorize', authorize_params.merge(client_id: 'no-such-client')

    expect(last_response.status).to be < 500
    expect(last_response.body).not_to include('ServerError')
  end
end
