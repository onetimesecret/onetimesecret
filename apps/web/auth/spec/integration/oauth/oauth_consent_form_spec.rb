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
require 'fileutils'
require 'json'
require 'jwt'
require 'nokogiri'
require 'tmpdir'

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

  def consent_form
    use_browser_headers
    get '/auth/authorize', authorize_params
    expect(last_response.status).to eq(200), "Consent page: #{last_response.status} #{last_response.body[0, 300]}"

    Nokogiri::HTML(last_response.body).at_css('#authorize-form')
  end

  # A browser submits hidden fields and checked boxes only. Leave any other
  # checkboxes in their initial state so a preselected permission is visible.
  def open_consent_form(select: %w[openid email])
    form   = consent_form
    fields = form.css('input[name]:not([disabled])').filter_map do |input|
      next if input['type'] == 'checkbox' && !input.key?('checked') && !select.include?(input['value'])

      [input['name'], input['value']]
    end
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

  def exchange_code(action, fields)
    response = submit(action, fields)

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
    json_body
  end

  it 'sends the browser back to the client with a code that /token accepts' do
    expect(exchange_code(*open_consent_form)).not_to have_key('refresh_token')
  end

  context 'when the client requests offline access with explicit consent', :aggregate_failures do
    let(:authorize_params) { super().merge(scope: 'openid email offline_access', prompt: 'consent') }

    it 'offers a single, labelled, unchecked choice for continuing access' do
      form   = consent_form
      inputs = form.css('input[value="offline_access"]')
      expect(inputs.size).to eq(1)
      input  = inputs.first
      expect(input['type']).to eq('checkbox')
      expect(input.key?('checked')).to be(false)
      expect(form.at_css("label[for='#{input['id']}']").text).to include('when you are offline')
    end

    it 'issues no refresh token when the person approves only the other permissions' do
      expect(exchange_code(*open_consent_form)).not_to have_key('refresh_token')
      expect(grants.get(:scopes).split).to match_array(%w[openid email])
    end

    it 'issues a refresh token when the person also selects offline access' do
      tokens = exchange_code(*open_consent_form(select: %w[openid email offline_access]))
      expect(tokens).to include('refresh_token' => a_string_matching(/\S/))
      expect(grants.get(:scopes).split).to match_array(%w[openid email offline_access])
    end

    def without_registered_offline_access
      client   = auth_db[:oauth_applications].where(client_id: client_id)
      original = client.get(:scopes)
      client.update(scopes: 'openid email')
      yield
    ensure
      client.update(scopes: original) if original
    end

    def expect_invalid_scope
      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location']).to start_with("#{redirect_uri}?")
      query = URI.decode_www_form(URI(last_response.headers['Location']).query).to_h
      expect(query).to include('error' => 'invalid_scope', 'state' => 'teststate')
      expect(grants.count).to eq(0)
    end

    it 'refuses an unregistered offline scope before showing the form' do
      use_browser_headers
      without_registered_offline_access { get '/auth/authorize', authorize_params }
      expect_invalid_scope
    end

    it 'rechecks the client registration when the person submits the form' do
      action, fields = open_consent_form(select: %w[openid email offline_access])
      without_registered_offline_access { submit(action, fields) }
      expect_invalid_scope
    end

    it 'includes openid without asking, and leaves the other permissions to the person' do
      form = consent_form
      expect(form.css('input[value="openid"]').map { |input| input['type'] }).to eq(%w[hidden])
      expect(form.css('input[type="checkbox"]').map { |input| input['value'] }).to eq(%w[email offline_access])
      expect(form.css('input[type="checkbox"][checked]')).to be_empty
      expect(form.text).to include('Confirm who you are')
    end

    it 'grants only openid when the person ticks nothing' do
      expect(exchange_code(*open_consent_form(select: []))).not_to have_key('refresh_token')
      expect(grants.get(:scopes)).to eq('openid')
    end

    # A person who ticked only this box used to get a grant without openid, and
    # the application then refused the token.
    it 'grants openid when the person ticks only offline access' do
      tokens = exchange_code(*open_consent_form(select: %w[offline_access]))
      expect(tokens).to include('refresh_token' => a_string_matching(/\S/))
      expect(grants.get(:scopes).split).to match_array(%w[openid offline_access])
    end

    it 'does not add openid when the application did not ask for it' do
      authorize_params[:scope] = 'email offline_access'
      form                     = consent_form
      expect(form.css('input[value="openid"]')).to be_empty
      expect(form.text).not_to include('Confirm who you are')
    end

    it 'refuses consent when the request contains no permissions' do
      action, fields = open_consent_form
      response       = submit(action, fields.reject { |field| field.first == 'scope[]' })
      expect(response.status).to eq(302)
      expect(URI.decode_www_form(URI(response.headers['Location']).query).to_h).to include('error' => 'consent_required')
      expect(grants.count).to eq(0)
    end
  end

  it 'returns cancellation to the client with the original state', :aggregate_failures do
    authorize_params[:state] = 'return + & "home"'
    cancel                   = URI(consent_form.document.at_css('a[href*="access_denied"]')['href'])
    expect(cancel.to_s).to start_with("#{redirect_uri}?")
    expect(URI.decode_www_form(cancel.query).to_h).to include(
      'error' => 'access_denied', 'state' => authorize_params[:state],
    )
  end

  it 'omits offline access when the client does not prompt for consent' do
    authorize_params[:scope] = 'openid email offline_access'
    expect(consent_form.css('input[value="offline_access"]')).to be_empty
  end

  it 'does not offer offline access as a default scope' do
    authorize_params.delete(:scope)
    authorize_params[:prompt] = 'consent'
    expect(consent_form.css('input[value="offline_access"]')).to be_empty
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
    fields.delete_if { |name, _| %w[_csrf shrimp].include?(name) }
    response       = submit(action, fields)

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

  # The session moves to a new id at a password change, and the secret behind
  # the form's token does not move with it (Onetime::Session::CsrfToken).
  it 'refuses a form opened before a password change and creates no grant', :aggregate_failures do
    action, fields = open_consent_form
    csrf_json_post(
      '/auth/change-password',
      password: AuthTestConstants::TEST_PASSWORD,
      'new-password': "Changed-#{SecureRandom.hex(8)}",
    )
    expect(last_response.status).to eq(200), last_response.body

    expect(submit(action, fields).status).to eq(403)
    expect(grants.count).to eq(0)
    expect(submit(*open_consent_form).status).to eq(302)
  end

  # The sign-in methods of an account whose address was never proven are removed
  # while the consent is under way (Auth::Operations::RemoveUnprovenAccess).
  it 'refuses a consent that the removal of the sign-in methods has overtaken', :aggregate_failures do
    auth_db[:accounts].where(id: @account_id).update(email_verified_at: nil, email_verification_hold: 'idp_unverified')
    customer             = Onetime::Customer.find_by_email(email)
    customer.verified_by = 'sso'
    customer.save
    action, fields       = open_consent_form
    customer.unproven_access_removal.value = Auth::Operations::RemoveUnprovenAccess::REMOVING

    expect(submit(action, fields).status).to eq(503)
    expect(grants.count).to eq(0)

    customer.unproven_access_removal.value = Familia.now.to_i - 5
    expect(submit(*open_consent_form).status).to eq(302)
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

  # Rodauth's default destination is its own login path, /login. No page serves
  # it, so the browser stopped at a 404.
  context 'when the visitor is signed out', :aggregate_failures do
    before { clear_cookies }

    let(:authorize_params) { super().merge(scope: 'openid email offline_access', prompt: 'consent') }

    def sign_in_location(query = authorize_params)
      use_browser_headers
      get "/auth/authorize?#{query.is_a?(String) ? query : URI.encode_www_form(query)}"
      expect(last_response.status).to eq(302)
      URI(last_response.headers['Location'])
    end

    def return_path(location)
      URI.decode_www_form(location.query.to_s).to_h['redirect']
    end

    it 'goes to the sign-in page and returns to the consent form with the same request' do
      location = sign_in_location
      expect(location.path).to eq('/signin')
      path     = return_path(location)
      expect(OT::Utils.safe_internal_path?(path)).to be(true)

      csrf_login(email)
      use_browser_headers
      get path

      expect(last_response.status).to eq(200)
      form   = Nokogiri::HTML(last_response.body).at_css('#authorize-form')
      expect(form).not_to be_nil
      fields = form.css('input[name]').to_h { |input| [input['name'], input['value']] }
      expect(fields).to include(
        'client_id' => client_id,
        'redirect_uri' => redirect_uri,
        'state' => 'teststate',
        'code_challenge' => code_challenge,
      )
    end

    # A client may send redirect_uri without percent-encoding. The sign-in page
    # refuses a return path that contains a raw `://`.
    it 'keeps the request when the client does not encode its redirect URI' do
      others = URI.encode_www_form(authorize_params.except(:redirect_uri))
      path   = return_path(sign_in_location("redirect_uri=#{redirect_uri}&#{others}"))

      expect(OT::Utils.safe_internal_path?(path)).to be(true)
      expect(URI.decode_www_form(URI(path).query).to_h).to eq(authorize_params.transform_keys(&:to_s))
    end

    it 'goes to the plain sign-in page when the sign-in page would refuse the return path' do
      location = sign_in_location(authorize_params.merge(state: 'x' * OT::Utils::RedirectPaths::MAX_PATH_LENGTH))

      expect(location.to_s).to eq('/signin')
    end

    it 'does not take the return path from the request' do
      path = return_path(sign_in_location(authorize_params.merge(redirect: 'https://evil.example')))

      expect(path).to start_with('/auth/authorize?')
    end

    it 'returns to the consent form after prompt=login signs the person out' do
      csrf_login(email)
      location = sign_in_location(authorize_params.merge(scope: 'openid email', prompt: 'login'))
      expect(location.path).to eq('/signin')

      csrf_login(email)
      use_browser_headers
      get return_path(location)

      expect(last_response.status).to eq(200)
      expect(Nokogiri::HTML(last_response.body).at_css('#authorize-form')).not_to be_nil
    end
  end

  context 'when the person chooses a different account', :aggregate_failures do
    let(:authorize_params) { super().merge(scope: 'openid email offline_access', prompt: 'consent') }
    let(:other_email)      { unique_test_email('oauth-consent-other') }

    def active_sessions
      auth_db[:account_active_session_keys].where(account_id: @account_id)
    end

    # The button is part of the form data only when the person presses it.
    def open_account_form
      form   = consent_form.document.at_css('#use-different-account-form')
      fields = form.css('input[name], button[name]').map { |field| [field['name'], field['value']] }
      [form['action'], fields]
    end

    def follow_redirect_as_browser
      location = last_response.headers['Location']
      use_browser_headers
      get location
      last_response
    end

    def sign_in_return_path
      location = URI(follow_redirect_as_browser.headers['Location'])
      expect(location.path).to eq('/signin')
      URI.decode_www_form(location.query).to_h['redirect']
    end

    it 'signs the person out and returns to the same request with the other account' do
      other_id = seed_account_with_password(other_email)
      response = submit(*open_account_form)

      expect(response.status).to eq(302)
      expect(URI(response.headers['Location']).path).to eq('/auth/authorize')
      return_path = sign_in_return_path
      expect(URI.decode_www_form(URI(return_path).query).to_h).to eq(authorize_params.transform_keys(&:to_s))
      expect(active_sessions.count).to eq(0)

      csrf_login(other_email)
      use_browser_headers
      get return_path
      page = Nokogiri::HTML(last_response.body)
      expect(page.at_css('main').text).to include(other_email)
      expect(page.at_css('main').text).not_to include(email)
      expect(page.css('input[value="offline_access"]').size).to eq(1)

      expect(submit(*open_consent_form).status).to eq(302)
      expect(grants.count).to eq(0)
      expect(auth_db[:oauth_grants].where(account_id: other_id).count).to eq(1)
    end

    it 'signs out only the switching browser even when the client requests global logout' do
      with_session(:switching_browser) do
        header 'Host', 'localhost:3000'
        csrf_login(email)
        expect(active_sessions.count).to eq(2)

        authorize_params[:global_logout] = '1'
        expect(submit(*open_account_form).status).to eq(302)
        expect(sign_in_return_path).to start_with('/auth/authorize?')
      end

      expect(active_sessions.count).to eq(1)
      expect(consent_form).not_to be_nil
    end

    it 'works when the client leaves the permissions to their default' do
      authorize_params.delete(:scope)

      expect(URI(submit(*open_account_form).headers['Location']).path).to eq('/auth/authorize')
      expect(sign_in_return_path).to start_with('/auth/authorize?')
    end

    it 'asks for one sign-in only when the client sent prompt=login' do
      # The first visit signs the person out; the second shows the form.
      authorize_params[:prompt] = 'login'
      use_browser_headers
      get '/auth/authorize', authorize_params
      csrf_login(email)
      submit(*open_account_form)
      return_path               = sign_in_return_path

      csrf_login(email)
      use_browser_headers
      get return_path
      expect(last_response.status).to eq(200)
    end

    it 'refuses the request without its token and keeps the person signed in' do
      action, fields = open_account_form
      response       = submit(action, fields.reject { |field| field.first == '_csrf' })

      expect(response.status).to eq(403)
      expect(consent_form).not_to be_nil
    end

    it 'does not sign the person out for a GET' do
      authorize_params[:use_different_account] = '1'

      expect(consent_form).not_to be_nil
    end
  end

  def error_page
    use_browser_headers
    get '/auth/authorize', authorize_params.merge(client_id: 'no-such-client')
    expect(last_response.status).to eq(200)
    Nokogiri::HTML(last_response.body)
  end

  it 'renders the error page for an unknown client', :aggregate_failures do
    page = error_page

    expect(page.at_css('.alert-danger').text).to include('client_id')
    expect(page.at_css('main a')['href']).to eq('/')
  end

  it 'names the application, the account and the destination', :aggregate_failures do
    text = consent_form.document.at_css('main').text.squeeze(" \n")

    expect(text).to include(auth_db[:oauth_applications].where(client_id: client_id).get(:name))
    expect(text).to include(email)
    expect(text).to include('localhost:3000')
  end

  # A reverse proxy may replace the Referrer-Policy header with no-referrer. A
  # browser then posts the form with `Origin: null`, and HttpOrigin answers 403.
  # The meta element overrides the header for the form's own navigation (ADR-049).
  it 'sets the referrer policy that the form POST needs in the document itself' do
    metas = [consent_form.document, error_page].map { |page| page.css('meta[name="referrer"]').map { |meta| meta['content'] } }

    expect(metas).to all(eq([Onetime::Middleware::Registry::REFERRER_POLICY]))
  end

  # The page loads the product stylesheet, and nothing else. Its policy is
  # `default-src 'self'`, so a browser ignores inline styles and scripts.
  context 'with the built stylesheet', :aggregate_failures do
    let(:public_dir) { Dir.mktmpdir }

    before { stub_const('Core::Views::ViteManifest::PUBLIC_DIR', public_dir) }
    after { FileUtils.remove_entry(public_dir) }

    def write_manifest
      FileUtils.mkdir_p(File.join(public_dir, 'dist', '.vite'))
      File.write(
        File.join(public_dir, 'dist', '.vite', 'manifest.json'),
        JSON.generate('main.ts' => { 'file' => 'assets/main.js' }, 'style.css' => { 'file' => 'assets/style.AAAA.css' }),
      )
    end

    def expect_only_stylesheets(page, hrefs)
      expect(page.css('link[rel="stylesheet"]').map { |link| link['href'] }).to eq(hrefs)
      expect(page.css('script, style, [style]')).to be_empty
      expect(last_response.headers['content-security-policy']).to eq("default-src 'self'")
    end

    it 'links it from the consent page and the error page' do
      write_manifest

      expect_only_stylesheets(consent_form.document, ['/dist/assets/style.AAAA.css'])
      expect_only_stylesheets(error_page, ['/dist/assets/style.AAAA.css'])
    end

    it 'still renders both pages before the frontend is built' do
      expect_only_stylesheets(consent_form.document, [])
      expect_only_stylesheets(error_page, [])
    end
  end
end
