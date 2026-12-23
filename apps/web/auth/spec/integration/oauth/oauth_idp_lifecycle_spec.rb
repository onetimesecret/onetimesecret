# apps/web/auth/spec/integration/oauth/oauth_idp_lifecycle_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration
# =============================================================================
#
# OAuth2/OIDC IdP — token lifecycle and claim correctness. Issue #3104.
#
# Complements oauth_idp_protocol_spec.rb (end-to-end SP→IdP loop) and
# oauth_idp_endpoints_spec.rb (per-endpoint error responses). This file
# focuses on the *protocol invariants downstream consumers actually depend
# on*:
#
#   - Refresh-token grant lifecycle (rotation in/out)
#   - Access-token expiration (DB-row gate)
#   - Access-token revocation (oauth_grants.revoked_at)
#   - ID-token claim completeness (iss/aud/sub/iat/exp/nonce/auth_time)
#   - ID-token signature kid matches a JWKS key
#   - /userinfo claim parity with id_token for the same grant
#   - email_verified is true only with mailbox proof (#4735)
#   - Scope downscoping: id_token + /userinfo respect grant scopes
#   - PKCE method=plain: gate is at /authorize (NOT /token) — finding
#
# Things deliberately NOT in scope here:
#   - Discovery doc shape (covered by oauth_idp_endpoints_spec.rb)
#   - PKCE S256 happy path (covered by oauth_idp_protocol_spec.rb)
#   - Code-reuse rejection (covered by oauth_idp_protocol_spec.rb)
#   - JWKS key rotation tolerance — no second key is provisioned in our
#     config (apps/web/auth/config/features/oauth.rb:239), so this is
#     untestable here. Flagged in commit body as follow-up.
#
# REQUIREMENTS:
# - Valkey on port 2121 (pnpm run test:database:start)
# - AUTH_DATABASE_URL set
# - AUTHENTICATION_MODE=full
# - AUTH_OAUTH_ENABLED=true (set below)
# - OAUTH_JWT_RSA_PRIVATE_KEY (generated below if absent)
# - OAUTH_SP_DEV_CLIENT_SECRET (generated below if absent)
#
# RUN (full-sqlite lane; see tests/lanes/README.md):
#   tests/lanes/run full-sqlite --only apps/web/auth/spec/integration/oauth/oauth_idp_lifecycle_spec.rb
#   tests/lanes/run full-sqlite   # whole lane: spec:integration:full, then spec:integration:oauth
#
# This spec lives at integration/oauth/ (not integration/full/) for the same reason
# the sibling oauth_idp_* specs do — the path-keyed MockAuthConfig matching
# /integration/full/ doesn't expose oauth_enabled? and would disable the IdP
# feature at boot. integration/oauth/ dodges that regex; the dedicated
# spec:integration:oauth rake task runs it under full mode.
# =============================================================================

require_relative 'oauth_helper'

require 'base64'
require 'cgi'
require 'digest'
require 'json'
require 'jwt'

RSpec.describe 'OAuth/OIDC IdP token lifecycle', :sqlite_database, type: :integration do
  let(:client_id)     { 'onetimesecret-sp-dev' }
  let(:client_secret) { ENV.fetch('OAUTH_SP_DEV_CLIENT_SECRET') }
  let(:redirect_uri)  { 'http://localhost:3000/auth/sso/local/callback' }
  let(:issuer)        { ENV.fetch('OAUTH_ISSUER') }

  let(:code_verifier) { SecureRandom.urlsafe_base64(64).tr('=', '') }
  let(:code_challenge) do
    Base64.urlsafe_encode64(Digest::SHA256.digest(code_verifier), padding: false)
  end

  # The RSA private key the IdP signs ID tokens / JWT access tokens with.
  let(:rsa_private)   { OpenSSL::PKey::RSA.new(ENV.fetch('OAUTH_JWT_RSA_PRIVATE_KEY')) }
  let(:rsa_public)    { rsa_private.public_key }
  let(:created_account_ids) { [] }
  let(:created_grant_ids)   { [] }

  before(:all) do
    boot_onetime_app

    unless Onetime.auth_config.oauth_enabled?
      raise <<~MSG
        OAuth IdP feature is not enabled in the booted Onetime app. Run this
        spec in isolation, or before any other integration spec that boots
        without AUTH_OAUTH_ENABLED.
      MSG
    end
  end

  # Per-example, not before(:all): on PostgreSQL clear_auth_database's
  # TRUNCATE ... CASCADE takes oauth_applications with it (FK to accounts).
  before { ensure_dev_oauth_client! }

  after do
    auth_db[:oauth_grants].where(id: created_grant_ids).delete unless created_grant_ids.empty?
    auth_db[:accounts].where(id: created_account_ids).delete unless created_account_ids.empty?
  end

  # ─── Helpers (mirror the existing two specs to keep this file independently
  #     runnable; the cost is small duplication).

  def create_verified_account
    create_account(status_id: 2) # Verified
  end

  # status_id 1 is Unverified, 2 is Verified (migrations/001_initial.rb).
  def create_account(status_id:)
    email = "oauth-lc-#{SecureRandom.hex(6)}@example.com"
    id    = auth_db[:accounts].insert(
      email: email,
      status_id: status_id,
      created_at: Time.now,
      updated_at: Time.now,
    )
    created_account_ids << id
    { id: id, email: email }
  end

  # Creates a verified Customer for an account row and links the two through
  # accounts.external_id, as signup does. verified_by is the provenance
  # Customer#mailbox_verified? reads: 'email' is mailbox proof, 'sso' is not.
  # The per-example Valkey flush in spec_helper removes the Customer.
  def link_customer(account, verified_by:)
    customer             = Onetime::Customer.create!(email: account[:email], role: 'customer')
    customer.verified    = true
    customer.verified_by = verified_by
    customer.save
    auth_db[:accounts].where(id: account[:id]).update(external_id: customer.extid)
    customer
  end

  # Seeds an oauth_grant row simulating a completed /authorize. The defaults
  # match what the gem would write for an `openid email profile` request with
  # S256 PKCE and a fixed nonce.
  def seed_authorization_code(account_id:, scopes: 'openid email profile',
                              challenge: code_challenge, method: 'S256',
                              nonce: nil, expires_at: Time.now + 300, claims: nil)
    app_id = auth_db[:oauth_applications].where(client_id: client_id).get(:id)
    code   = SecureRandom.urlsafe_base64(32)

    grant_id = auth_db[:oauth_grants].insert(
      account_id: account_id,
      oauth_application_id: app_id,
      code: code,
      redirect_uri: redirect_uri,
      expires_in: expires_at,
      scopes: scopes,
      created_at: Time.now,
      code_challenge: challenge,
      code_challenge_method: method,
      access_type: 'online',
      nonce: nonce,
      claims: claims, # the raw `claims` request parameter, as oidc_grant_params stores it
    )
    created_grant_ids << grant_id
    { id: grant_id, code: code }
  end

  def basic_auth_header(id: client_id, secret: client_secret)
    'Basic ' + Base64.strict_encode64("#{id}:#{secret}")
  end

  # Posts an auth-code redemption. Returns the parsed JSON body, with the raw
  # response available via last_response for status assertions.
  def post_token_for_code(code, verifier: code_verifier, redirect: redirect_uri)
    header 'Host', 'localhost:3000'
    header 'Authorization', basic_auth_header
    header 'Accept', 'application/json'
    post '/auth/token',
      {
        grant_type: 'authorization_code',
        code: code,
        redirect_uri: redirect,
        code_verifier: verifier,
      }
    JSON.parse(last_response.body)
  end

  # Posts a refresh-token grant. Returns the parsed JSON body.
  def post_token_for_refresh(refresh_token)
    header 'Host', 'localhost:3000'
    header 'Authorization', basic_auth_header
    header 'Accept', 'application/json'
    post '/auth/token',
      {
        grant_type: 'refresh_token',
        refresh_token: refresh_token,
      }
    JSON.parse(last_response.body)
  end

  # GETs /userinfo with a Bearer token. Returns last_response unchanged so
  # the caller can assert status before parsing.
  def get_userinfo(access_token)
    header 'Host', 'localhost:3000'
    header 'Authorization', "Bearer #{access_token}"
    get '/auth/userinfo'
    last_response
  end

  # Convenience: redeem a freshly seeded grant for a verified account and
  # hand back {access_token, refresh_token, id_token, grant_id}. Used by
  # specs that don't care about the redemption step itself.
  #
  # NOTE on `with_refresh`: when the :oidc feature is enabled (it is in our
  # config), the gem ONLY issues a refresh_token when `offline_access` is in
  # the granted scopes — see oidc.rb:769-773. Default left off so callers
  # only opt-in when they actually need it.
  def redeem_fresh_grant(scopes: 'openid email profile', nonce: nil, with_refresh: false, link_verified_by: nil)
    scopes  = "#{scopes} offline_access" if with_refresh && !scopes.split.include?('offline_access')
    account = create_verified_account
    link_customer(account, verified_by: link_verified_by) if link_verified_by
    grant   = seed_authorization_code(account_id: account[:id], scopes: scopes, nonce: nonce)
    body    = post_token_for_code(grant[:code])
    raise "redeem_fresh_grant failed: #{last_response.status} #{last_response.body}" unless last_response.status == 200

    body.merge('account' => account, 'grant_id' => grant[:id])
  end

  describe 'per-client access tokens' do
    shared_examples 'a bearer bound to its grant' do
      it 'rejects a previously issued bearer if the client changes format' do
        token = redeem_fresh_grant.fetch('access_token')
        expect(get_userinfo(token).status).to eq(200)
        allow_any_instance_of(Auth::Config).to receive(:oauth_paseto_client?)
          .with(client_id).and_return(!token.start_with?('v4.public.'))
        expect(get_userinfo(token).status).to eq(401)
      end

      it 'rejects a revoked grant when another grant has the same account, client and scopes', :aggregate_failures do
        scopes   = 'openid email profile offline_access'
        original = redeem_fresh_grant(scopes: scopes)
        second   = seed_authorization_code(account_id: original.fetch('account')[:id], scopes: scopes)
        current  = post_token_for_code(second.fetch(:code))
        expect(get_userinfo(original.fetch('access_token')).status).to eq(200)

        header 'Authorization', basic_auth_header
        post '/auth/revoke', { token: original.fetch('refresh_token'), token_type_hint: 'refresh_token' }
        expect(last_response.status).to eq(200)
        expect(get_userinfo(original.fetch('access_token')).status).to eq(401)
        expect(get_userinfo(current.fetch('access_token')).status).to eq(200)
      end

      it 'rejects a bearer once the grant expires or its scope changes' do
        response = redeem_fresh_grant
        grant    = auth_db[:oauth_grants].where(id: response.fetch('grant_id'))
        grant.update(scopes: 'openid')
        expect(get_userinfo(response.fetch('access_token')).status).to eq(401)
        grant.update(scopes: 'openid email profile', expires_in: Time.now - 10)
        expect(get_userinfo(response.fetch('access_token')).status).to eq(401)
      end
    end

    include_examples 'a bearer bound to its grant'

    it 'keeps the unlisted development client on JWT for both grants' do
      original = redeem_fresh_grant(with_refresh: true)
      renewed  = post_token_for_refresh(original.fetch('refresh_token'))

      [original, renewed].each do |response|
        token    = response.fetch('access_token')
        payload  = JWT.decode(token, rsa_public, true, algorithm: 'RS256').first
        expect(payload.fetch('client_id')).to eq(client_id)
        expect(payload.fetch('grant_id')).to eq(original.fetch('grant_id'))
        identity = JWT.decode(response.fetch('id_token'), rsa_public, true, algorithm: 'RS256').first
        expect(identity).not_to have_key('grant_id')
        expect(get_userinfo(token).status).to eq(200)
      end
    end

    # The upgrade case in the changelog: release 0.27.0 issued JWT access
    # tokens with a scope claim and no grant_id. Such a token is refused
    # until its client refreshes, and the refresh returns a bound token.
    it 'rejects a JWT access token with no grant_id until the client refreshes', :aggregate_failures do
      original            = redeem_fresh_grant(with_refresh: true)
      payload, jwt_header = JWT.decode(original.fetch('access_token'), rsa_public, true, algorithm: 'RS256')
      unbound             = JWT.encode(payload.except('grant_id'), rsa_private, 'RS256', jwt_header)

      expect(payload).to include('scope', 'grant_id')
      expect(get_userinfo(unbound).status).to eq(401)

      renewed = post_token_for_refresh(original.fetch('refresh_token'))
      expect(get_userinfo(renewed.fetch('access_token')).status).to eq(200)
    end

    context 'with a registered PASETO client' do
      let(:client_id) { 'ots-paseto-spec' }
      let(:applications) { auth_db[:oauth_applications] }

      before do
        dev = applications.where(client_id: 'onetimesecret-sp-dev').first
        applications.insert(dev.except(:id).merge(client_id: client_id))
      end

      after { applications.where(client_id: client_id).delete }

      include_examples 'a bearer bound to its grant'

      def check_paseto_response(response)
        token    = response.fetch('access_token')
        expect(token).to start_with('v4.public.')
        expect(response.fetch('token_type').downcase).to eq('bearer')
        expect(response.fetch('expires_in')).to eq(3600)
        identity = JWT.decode(response.fetch('id_token'), rsa_public, true, algorithm: 'RS256').first
        digest   = Base64.urlsafe_encode64(Digest::SHA256.digest(token)[0, 16], padding: false)
        expect(identity.fetch('at_hash')).to eq(digest)
        expect(identity.fetch('aud')).to eq(client_id)
        expect(identity).not_to have_key('grant_id')
        expect(get_userinfo(token).status).to eq(200)
        expect(JSON.parse(last_response.body).fetch('sub')).to eq(identity.fetch('sub'))
      end

      it 'issues PASETO on exchange and refresh, binding each JWT ID token to the bearer' do
        original = redeem_fresh_grant(with_refresh: true, nonce: 'oidc-nonce')
        check_paseto_response(original)
        renewed  = post_token_for_refresh(original.fetch('refresh_token'))
        check_paseto_response(renewed)
        expect(renewed.fetch('refresh_token')).not_to eq(original.fetch('refresh_token'))
        expect(renewed.fetch('access_token')).not_to eq(original.fetch('access_token'))
        expect(post_token_for_refresh(original.fetch('refresh_token')).fetch('error')).to eq('invalid_grant')
      end

      it 'supports an explicitly public registration with S256 PKCE' do
        applications.where(client_id: client_id).update(token_endpoint_auth_method: 'none')
        grant = seed_authorization_code(account_id: create_verified_account[:id])
        header 'Host', 'localhost:3000'
        header 'Accept', 'application/json'
        post '/auth/token',
          {
            grant_type: 'authorization_code',
            code: grant[:code],
            client_id: client_id,
            code_verifier: code_verifier,
            redirect_uri: redirect_uri,
          }
        expect(last_response.status).to eq(200)
        check_paseto_response(JSON.parse(last_response.body))
      end

      it 'rejects an invalid PASETO and an ID token as bearers' do
        response = redeem_fresh_grant
        expect(get_userinfo('v4.public.invalid').status).to eq(401)
        expect(get_userinfo(response.fetch('id_token')).status).to eq(401)
      end
    end
  end

  # ─── Refresh-token grant ─────────────────────────────────────────────────
  describe 'Refresh-token grant' do
    it 'omits refresh_token when scope does NOT include offline_access (gem behavior)' do
      # FINDING: with :oidc enabled, oidc.rb:769-773 wraps the base
      # generate_token in a check that ANDs `should_generate_refresh_token`
      # with `scopes.include?("offline_access")`. So a plain
      # `openid email profile` grant returns NO refresh_token. The OAuth-only
      # path (without :oidc) would issue one unconditionally for code grants.
      # SPs that need offline access must request `offline_access` explicitly.
      result = redeem_fresh_grant # default scope, no offline_access
      expect(result['access_token']).to be_a(String)
      expect(result['refresh_token']).to be_nil,
        "Expected no refresh_token absent offline_access; got: #{result.inspect}"
    end

    it 'issues a refresh_token when scope includes offline_access' do
      result = redeem_fresh_grant(with_refresh: true)
      expect(result['refresh_token']).to be_a(String).and(satisfy { |s| !s.empty? })
      expect(result['access_token']).to  be_a(String).and(satisfy { |s| !s.empty? })
    end

    it 'redeems a refresh_token for a new access_token (happy path)' do
      result     = redeem_fresh_grant(with_refresh: true)
      refresh_v1 = result.fetch('refresh_token')

      body = post_token_for_refresh(refresh_v1)
      expect(last_response.status).to eq(200), "Body: #{last_response.body}"
      expect(body['access_token']).to be_a(String).and(satisfy { |s| !s.empty? })
      expect(body['token_type'].to_s.downcase).to eq('bearer')
      # NOTE: we don't assert access_token != access_v1. The gem derives jti
      # from SHA256(aud:iat) (oauth_jwt_base.rb:98-106) and uses Time.now.to_i
      # for iat, so two redemptions in the same wallclock second produce
      # byte-identical JWTs. This is a known JWT-with-1s-resolution quirk,
      # not a protocol invariant we can portably assert on.
    end

    it 'rotates the refresh_token on each redemption (oauth_refresh_token_protection_policy="rotation")' do
      # apps/web/auth/config/features/oauth.rb:144 sets the policy to
      # "rotation". Under that policy the gem invokes _generate_refresh_token
      # at oauth_base.rb:685 on every refresh, overwriting the column with a
      # new SHA256 hash. The new refresh_token in the response MUST differ
      # from the one we sent.
      result     = redeem_fresh_grant(with_refresh: true)
      refresh_v1 = result.fetch('refresh_token')

      body = post_token_for_refresh(refresh_v1)
      expect(last_response.status).to eq(200), "Body: #{last_response.body}"

      refresh_v2 = body['refresh_token']
      expect(refresh_v2).to be_a(String).and(satisfy { |s| !s.empty? })
      expect(refresh_v2).not_to eq(refresh_v1), 'expected refresh_token to rotate'
    end

    it 'rejects reuse of the previous refresh_token after rotation (invalid_grant)' do
      # Gem mechanic (oauth_base.rb:619-637 + 674): the lookup hashes the
      # supplied refresh_token with SHA256 and queries
      # oauth_grants_refresh_token_hash_column. After rotation overwrote the
      # row, the old plaintext hashes to a value no longer present → the
      # dataset is empty → invalid_grant. Note this is NOT done via
      # revoked_at; rotation overwrites in place.
      result     = redeem_fresh_grant(with_refresh: true)
      refresh_v1 = result.fetch('refresh_token')

      first_body  = post_token_for_refresh(refresh_v1)
      expect(last_response.status).to eq(200), "First refresh failed: #{first_body.inspect}"

      second_body = post_token_for_refresh(refresh_v1)
      expect(last_response.status).to be_between(400, 499),
        "Expected refresh-reuse to be rejected; got #{last_response.status} #{second_body.inspect}"
      expect(second_body['error']).to eq('invalid_grant'),
        "Expected invalid_grant; got: #{second_body.inspect}"
    end

    it 'rejects an unknown refresh_token (invalid_grant)' do
      body = post_token_for_refresh("not-a-real-token-#{SecureRandom.hex(16)}")
      expect(last_response.status).to be_between(400, 499)
      expect(body['error']).to eq('invalid_grant'), "Got: #{body.inspect}"
    end
  end

  # ─── Access-token expiration ─────────────────────────────────────────────
  describe 'Access-token expiration' do
    # Access tokens in our setup are JWTs (oauth_jwt_access_tokens=true by
    # gem default; :oidc depends on :oauth_jwt). The JWT itself carries
    # iat+exp; /userinfo decodes it with JWT.decode AND then looks the grant
    # up via valid_oauth_grant_ds, which filters by the DB
    # `expires_in > CURRENT_TIMESTAMP`. Either gate can fail it.

    it 'rejects /userinfo when the JWT exp claim is in the past (JWT-level gate)' do
      # History: this example used to be titled 'FINDING: does NOT enforce JWT
      # exp at /userinfo' and asserted 200. Upstream rodauth-oauth's json-jwt
      # branch (oauth_jwt_base.rb) validated claims with an AND-chain of
      # failure conditions, so it only rejected a token when every claim was
      # bad at once; a validly signed JWT with a past `exp` slipped through
      # and only the DB-row gate (next example) stopped it. Issue #3231.
      #
      # The fork pinned in the Gemfile (1.6.6.ots1, ref b0e7ceb0) rewrites
      # that check as PASS conditions:
      #   claims_valid = (!claims[:exp] || Time.at(claims[:exp]) >= now) && ...
      #   return unless claims_valid
      # so an expired JWT is now rejected before the grant lookup. This
      # example pins the fixed behavior: same forged token, expect 401.
      account           = create_verified_account
      grant             = seed_authorization_code(account_id: account[:id])
      redeemed          = post_token_for_code(grant[:code])
      expect(last_response.status).to eq(200), "Body: #{last_response.body}"
      live_access_token = redeemed.fetch('access_token')

      # Decode (with signature verification) to learn the real claims, then
      # re-sign the same payload with iat/exp pushed into the past.
      live_payload, live_header = JWT.decode(
        live_access_token,
        rsa_public,
        true,
        algorithm: 'RS256',
      )
      past_payload              = live_payload.merge(
        'iat' => Time.now.to_i - 7200,
        'exp' => Time.now.to_i - 3600, # 1 hour ago
      )
      past_token                = JWT.encode(
        past_payload,
        rsa_private,
        'RS256',
        live_header.merge('typ' => 'at+jwt'),
      )

      get_userinfo(past_token)
      expect(last_response.status).to eq(401),
        'Expected 401: the pinned rodauth-oauth fork enforces JWT exp at /userinfo. ' \
        "A 200 means the JWT-level gate regressed. Body: #{last_response.body[0, 200]}"
    end

    it 'rejects /userinfo when the DB grant row is expired (DB-row gate)' do
      # /userinfo line 142 in oidc.rb looks up the grant via
      # valid_oauth_grant_ds (oauth_base.rb:596-602) which filters
      # `expires_in >= CURRENT_TIMESTAMP`. Forcing the row's expires_in into
      # the past while leaving the JWT intact tests THIS gate specifically.
      account      = create_verified_account
      grant        = seed_authorization_code(account_id: account[:id])
      redeemed     = post_token_for_code(grant[:code])
      expect(last_response.status).to eq(200), "Body: #{last_response.body}"
      access_token = redeemed.fetch('access_token')

      # /token's UPDATE just refreshed expires_in to "now + 3600". Push it
      # back to "1 hour ago" so the grant row no longer satisfies the
      # valid_oauth_grant_ds filter.
      auth_db[:oauth_grants].where(id: grant[:id])
        .update(expires_in: Time.now - 3600)

      get_userinfo(access_token)
      expect(last_response.status).to eq(401),
        "Expected 401 with stale grant row; got #{last_response.status}: #{last_response.body}"
    end
  end

  # ─── Revocation surface ──────────────────────────────────────────────────
  describe 'Token revocation surface' do
    it 'invalidates /userinfo after the grant row is revoked' do
      # /revoke is covered for protocol shape in the endpoints spec; here we
      # just need the downstream consequence: once oauth_grants.revoked_at is
      # set, /userinfo must reject the bearer (valid_oauth_grant_ds filters
      # revoked_at IS NULL).
      account      = create_verified_account
      grant        = seed_authorization_code(account_id: account[:id])
      redeemed     = post_token_for_code(grant[:code])
      expect(last_response.status).to eq(200), "Body: #{last_response.body}"
      access_token = redeemed.fetch('access_token')

      # Sanity: token works first.
      get_userinfo(access_token)
      expect(last_response.status).to eq(200), "Pre-revoke userinfo failed: #{last_response.body}"

      # Revoke directly in the DB to skip a second /revoke round-trip (its
      # behavior is asserted elsewhere; we want the downstream effect here).
      auth_db[:oauth_grants].where(id: grant[:id]).update(revoked_at: Time.now)

      get_userinfo(access_token)
      expect(last_response.status).to eq(401),
        "Expected 401 after revoke; got #{last_response.status}: #{last_response.body}"
    end

    # The token and userinfo endpoints carry no Rack session, so the session
    # gate's suspension check never sees them. Suspending the account revokes
    # its grants instead (Auth::Operations::Customers::SetSuspension).
    it 'revokes the access and refresh tokens of an account when it is suspended', :aggregate_failures do
      redeemed = redeem_fresh_grant(with_refresh: true, link_verified_by: 'email')
      customer = Onetime::Customer.find_by_extid(
        auth_db[:accounts].where(id: redeemed['account'][:id]).get(:external_id),
      )
      get_userinfo(redeemed.fetch('access_token'))
      expect(last_response.status).to eq(200), "Pre-suspend userinfo failed: #{last_response.body}"

      Auth::Operations::Customers::SetSuspension.new(
        customer: customer, suspended: true, actor: 'oauth-lifecycle-spec',
      ).call

      expect(auth_db[:oauth_grants].where(id: redeemed['grant_id']).get(:revoked_at)).not_to be_nil
      get_userinfo(redeemed.fetch('access_token'))
      expect(last_response.status).to eq(401)
      post_token_for_refresh(redeemed.fetch('refresh_token'))
      expect(last_response.status).to eq(400)
    end

    # An account suspended before the sweep existed keeps its grants until an
    # operator suspends it again, which reruns the sweep.
    it 'revokes the grants of an already suspended account when it is suspended again', :aggregate_failures do
      redeemed           = redeem_fresh_grant(with_refresh: true, link_verified_by: 'email')
      customer           = Onetime::Customer.find_by_extid(
        auth_db[:accounts].where(id: redeemed['account'][:id]).get(:external_id),
      )
      customer.suspended = true
      customer.save

      result = Auth::Operations::Customers::SetSuspension.new(
        customer: customer, suspended: true, actor: 'oauth-lifecycle-spec',
      ).call

      expect(result.status).to eq(:no_change)
      expect(result.oauth_grants_revoked).to eq(1)
      expect(auth_db[:oauth_grants].where(id: redeemed['grant_id']).get(:revoked_at)).not_to be_nil
      post_token_for_refresh(redeemed.fetch('refresh_token'))
      expect(last_response.status).to eq(400)
    end

    # An account created before the external_id backfill is matched by email,
    # as Hooks::Account.resolve_customer matches it.
    it 'revokes the grants of a suspended account that has no external_id', :aggregate_failures do
      redeemed   = redeem_fresh_grant(with_refresh: true, link_verified_by: 'email')
      account_id = redeemed['account'][:id]
      customer   = Onetime::Customer.find_by_extid(auth_db[:accounts].where(id: account_id).get(:external_id))
      auth_db[:accounts].where(id: account_id).update(external_id: nil)

      Auth::Operations::Customers::SetSuspension.new(
        customer: customer, suspended: true, actor: 'oauth-lifecycle-spec',
      ).call

      expect(auth_db[:oauth_grants].where(id: redeemed['grant_id']).get(:revoked_at)).not_to be_nil
      post_token_for_refresh(redeemed.fetch('refresh_token'))
      expect(last_response.status).to eq(400)
    end
  end

  # ─── ID-token claim completeness ─────────────────────────────────────────
  describe 'ID-token claims' do
    let(:fixed_nonce) { "nonce-#{SecureRandom.hex(8)}" }

    # Decodes the id_token from a redemption result, returning [payload, header].
    def decode_id_token(result)
      JWT.decode(
        result.fetch('id_token'),
        rsa_public,
        true,
        algorithm: 'RS256',
        verify_iat: false,
      ) # iat is exercised in its own example
    end

    it 'sets iat to roughly "now" and exp to iat + oauth_access_token_expires_in' do
      # Gem: oauth_jwt.rb:114 sets `iat: Time.now.to_i`; line 131 sets
      # `exp: issued_at + oauth_access_token_expires_in`. Our config pins
      # the latter to 3600 (apps/web/auth/config/features/oauth.rb:137).
      # NOTE: jwt_claims is shared by both access tokens and id_token claims
      # (oidc.rb id_token_claims calls jwt_claims first), so iat/exp on the
      # id_token follow the same formula.
      before_t = Time.now.to_i
      result   = redeem_fresh_grant
      after_t  = Time.now.to_i + 1

      payload, _h = decode_id_token(result)

      expect(payload['iat']).to be_between(before_t, after_t),
        "iat=#{payload['iat']} outside [#{before_t}, #{after_t}]"
      expect(payload['exp']).to eq(payload['iat'] + 3600),
        "exp(#{payload['exp']}) != iat(#{payload['iat']}) + 3600"
    end

    it 'sets iss=issuer, aud=client_id, sub=account_id' do
      # aud: oauth_jwt_audience returns oauth_application[client_id] when
      # is_authorization_server? (oauth_jwt_base.rb:45-46). sub: by default
      # the public subject is the account row's id as a string (jwt_subject
      # at oidc.rb:363+).
      result      = redeem_fresh_grant
      payload, _h = decode_id_token(result)

      expect(payload['iss']).to eq(issuer)
      expect(payload['aud']).to eq(client_id)
      expect(payload['sub']).to eq(result['account'][:id].to_s)
    end

    it 'propagates the grant nonce into the id_token' do
      # oidc.rb:562 sets claims[:nonce] from
      # oauth_grants[oauth_grants_nonce_column] when present. Seeded
      # directly here — we don't go through /authorize.
      account = create_verified_account
      grant   = seed_authorization_code(account_id: account[:id], nonce: fixed_nonce)
      body    = post_token_for_code(grant[:code])
      expect(last_response.status).to eq(200), "Body: #{last_response.body}"

      payload, _h = JWT.decode(
        body.fetch('id_token'),
        rsa_public,
        true,
        algorithm: 'RS256',
        verify_iat: false,
      )
      expect(payload['nonce']).to eq(fixed_nonce)
    end

    it 'omits nonce when the grant has none' do
      # Same hook as above — nil column means the gem skips setting the
      # claim (oidc.rb:562 guards with `if oauth_grant[..nonce]`).
      result      = redeem_fresh_grant
      payload, _h = decode_id_token(result)
      expect(payload).not_to have_key('nonce')
    end

    it 'omits auth_time for accounts without an active session row (#3233)' do
      # rodauth-oauth's id_token_claims (oidc.rb:567) unconditionally calls
      # `get_oidc_account_last_login_at(account_id).to_i`. With no
      # active_sessions row the helper returns nil, nil.to_i==0, and the
      # gem would emit `auth_time: 0` — a NumericDate of 1970-01-01, which
      # OIDC Core §2 does not allow ("Time when the End-User authentication
      # occurred").
      #
      # apps/web/auth/config/features/oauth.rb overrides id_token_claims to
      # drop :auth_time when it serializes to 0. A non-zero auth_time from
      # an active session still passes through.
      result      = redeem_fresh_grant
      payload, _h = decode_id_token(result)
      expect(payload).not_to have_key('auth_time'),
        "Expected auth_time to be omitted absent an active_sessions row; got #{payload['auth_time'].inspect}"
    end

    it 'signs with a kid advertised in JWKS' do
      # The gem uses the json-jwt branch when both gems are present
      # (oauth_jwt_base.rb:132). Signing uses `JSON::JWK.new(key)` for the
      # signing JWK (line 188), and JWKS uses `jwk_export` which is also
      # `JSON::JWK.new(key)` (line 152-154). The kids must match.
      #
      # IMPORTANT: don't precompute `JWT::JWK.new(key).kid` — that's the
      # ruby-jwt thumbprint, which uses a different algorithm from json-jwt
      # and won't match what the gem emits. Just assert membership in the
      # JWKS set.
      result               = redeem_fresh_grant
      _payload, jwt_header = decode_id_token(result)

      id_token_kid = jwt_header['kid']
      expect(id_token_kid).to be_a(String).and(satisfy { |s| !s.empty? }),
        "id_token has no kid header: #{jwt_header.inspect}"

      header 'Host', 'localhost:3000'
      get '/auth/jwks'
      expect(last_response.status).to eq(200)
      jwks_kids = JSON.parse(last_response.body)['keys'].map { |k| k['kid'] }
      expect(jwks_kids).to include(id_token_kid),
        "JWKS kids=#{jwks_kids.inspect} did not include id_token kid=#{id_token_kid.inspect}"
    end
  end

  # ─── /userinfo claim parity with id_token ───────────────────────────────
  describe '/userinfo claim parity with id_token' do
    it 'returns the same sub/email/email_verified as the id_token for the same grant' do
      # oidc.rb /userinfo (line 159) calls fill_with_account_claims, the
      # same helper that id_token claim-filling uses (oidc.rb:553). So for
      # the same scopes the user-facing claims should match the id_token.
      # The account's Customer has mailbox proof, so email_verified is true
      # (see 'email_verified claim' below).
      result         = redeem_fresh_grant(link_verified_by: 'email')
      id_payload, _h = JWT.decode(
        result.fetch('id_token'),
        rsa_public,
        true,
        algorithm: 'RS256',
        verify_iat: false,
      )

      access_token   = result.fetch('access_token')
      get_userinfo(access_token)
      expect(last_response.status).to eq(200), "Body: #{last_response.body}"
      userinfo       = JSON.parse(last_response.body)

      expect(userinfo['sub']).to eq(id_payload['sub'])
      expect(userinfo['email']).to eq(id_payload['email']).and(eq(result['account'][:email]))
      expect(userinfo['email_verified']).to eq(id_payload['email_verified']).and(be(true))
    end
  end

  # ─── email_verified needs mailbox proof (#4735) ─────────────────────────
  describe 'email_verified claim' do
    # hooks/oauth.rb asserts email_verified: true only when the accounts row
    # is Verified AND the linked Customer has mailbox proof
    # (Customer#mailbox_verified?) from a provenance in
    # OIDC_EMAIL_VERIFIED_BY, which leaves out 'invite_token'. An SSO-created
    # account opens Verified on the IdP's word alone, which is not mailbox
    # proof. Every other case is false, never a missing claim. Each example
    # reads both the ID token and /userinfo; the gem fills both through
    # fill_with_account_claims.

    # Redeems a fresh grant for the account and returns
    # [id_token_payload, userinfo_body]. `claims` is the raw OIDC `claims`
    # request parameter (JSON) that /authorize would store on the grant.
    def claims_for(account, scopes: 'openid email profile', claims: nil)
      grant = seed_authorization_code(account_id: account[:id], scopes: scopes, claims: claims)
      body  = post_token_for_code(grant[:code])
      expect(last_response.status).to eq(200), "Token body: #{last_response.body}"

      id_payload, _h = JWT.decode(
        body.fetch('id_token'),
        rsa_public,
        true,
        algorithm: 'RS256',
        verify_iat: false,
      )

      get_userinfo(body.fetch('access_token'))
      expect(last_response.status).to eq(200), "Userinfo body: #{last_response.body}"

      [id_payload, JSON.parse(last_response.body)]
    end

    it 'is true for a Verified row whose Customer has mailbox proof (verified_by email)' do
      account = create_verified_account
      link_customer(account, verified_by: 'email')

      id_payload, userinfo = claims_for(account)

      expect(id_payload).to include('email' => account[:email], 'email_verified' => true)
      expect(userinfo).to include('email' => account[:email], 'email_verified' => true)
    end

    it 'is false for a Verified row whose Customer was verified by SSO' do
      account  = create_verified_account
      customer = link_customer(account, verified_by: 'sso')
      expect(customer.verified?).to be(true)
      expect(customer.mailbox_verified?).to be(false)

      id_payload, userinfo = claims_for(account)

      expect(id_payload).to include('email' => account[:email], 'email_verified' => false)
      expect(userinfo).to include('email' => account[:email], 'email_verified' => false)
    end

    it 'is false for a Customer verified by an invite signup (verified_by invite_token)' do
      # The invitation API returns the signup token to the inviter, so the
      # inviter can sign up as the invited address without access to its
      # mailbox. 'invite_token' is therefore not mailbox proof either
      # (Customer::MAILBOX_VERIFIED_BY).
      account  = create_verified_account
      customer = link_customer(account, verified_by: 'invite_token')
      expect(customer.mailbox_verified?).to be(false)

      id_payload, userinfo = claims_for(account)

      expect(id_payload).to include('email' => account[:email], 'email_verified' => false)
      expect(userinfo).to include('email' => account[:email], 'email_verified' => false)
    end

    %w[colonel_admin cli_provision].each do |verified_by|
      it "is true for a Customer an operator verified (verified_by #{verified_by})" do
        account = create_verified_account
        link_customer(account, verified_by: verified_by)

        id_payload, userinfo = claims_for(account)

        expect(id_payload).to include('email' => account[:email], 'email_verified' => true)
        expect(userinfo).to include('email' => account[:email], 'email_verified' => true)
      end
    end

    it 'is false for a Verified row with no linked Customer' do
      account = create_verified_account
      expect(Onetime::Customer.find_by_email(account[:email])).to be_nil

      id_payload, userinfo = claims_for(account)

      expect(id_payload).to include('email_verified' => false)
      expect(userinfo).to include('email_verified' => false)
    end

    it 'is false for an Unverified row even when the Customer has mailbox proof' do
      account = create_account(status_id: 1) # Unverified
      link_customer(account, verified_by: 'email')

      id_payload, userinfo = claims_for(account)

      expect(id_payload).to include('email_verified' => false)
      expect(userinfo).to include('email_verified' => false)
    end

    it 'is false when reading the mailbox proof raises' do
      account = create_verified_account
      link_customer(account, verified_by: 'email')
      # The lookup returns the real Customer; only its mailbox proof fails.
      allow(Onetime::Customer).to receive(:find_by_extid).and_wrap_original do |original, *args|
        found = original.call(*args)
        allow(found).to receive(:mailbox_verified?).and_raise(StandardError, 'datastore down') if found
        found
      end

      id_payload, userinfo = claims_for(account)

      expect(id_payload).to include('email_verified' => false)
      expect(userinfo).to include('email_verified' => false)
    end

    # The `claims` request parameter (OIDC Core 1.0 section 5.5) comes from
    # the browser at /authorize and is stored on the grant as given. Its
    # `value` and `values` members say which value the client would like;
    # they must not set or remove the value we send. features/oauth.rb
    # overrides the gem's proxy_get_param so they are ignored.
    describe 'with a claims request parameter' do
      def claims_param(target_claims, targets: %w[id_token userinfo])
        JSON.generate(targets.to_h { |target| [target, target_claims] })
      end

      it 'ignores a requested value: true for an SSO-verified Customer' do
        account = create_verified_account
        link_customer(account, verified_by: 'sso')

        id_payload, userinfo = claims_for(
          account,
          claims: claims_param({ 'email_verified' => { 'value' => true } }),
        )

        expect(id_payload).to include('email_verified' => false)
        expect(userinfo).to include('email_verified' => false)
      end

      it 'ignores a requested value: true for an Unverified row with scope openid only' do
        account = create_account(status_id: 1) # Unverified, no Customer

        id_payload, userinfo = claims_for(
          account,
          scopes: 'openid',
          claims: claims_param({ 'email_verified' => { 'value' => true } }),
        )

        expect(id_payload).to include('email_verified' => false)
        expect(userinfo).to include('email_verified' => false)
      end

      it 'keeps email_verified when values lists the real value' do
        account = create_verified_account
        link_customer(account, verified_by: 'sso')

        id_payload, userinfo = claims_for(
          account,
          claims: claims_param({ 'email_verified' => { 'values' => [false] } }),
        )

        expect(id_payload).to include('email_verified' => false)
        expect(userinfo).to include('email_verified' => false)
      end

      it 'ignores requested values for preferred_username and name' do
        account  = create_verified_account
        customer = link_customer(account, verified_by: 'email')

        id_payload, userinfo = claims_for(
          account,
          claims: claims_param(
            {
              'preferred_username' => { 'value' => 'admin' },
              'name' => { 'value' => 'Admin' },
            },
          ),
        )

        expected = { 'preferred_username' => customer.custid, 'name' => customer.custid }
        expect(id_payload).to include(expected)
        expect(userinfo).to include(expected)
      end
    end
  end

  # ─── Scope downscoping ──────────────────────────────────────────────────
  describe 'Scope downscoping' do
    it 'omits email claims from id_token and /userinfo when scope=openid only' do
      # The gem doesn't downscope between /authorize and /token — it reads
      # what's stored in oauth_grants.scopes. With only `openid` granted,
      # OIDC_SCOPES_MAP & oauth_scopes = ∅ (oidc.rb:539), so
      # fill_with_account_claims for the id_token gets skipped. /userinfo
      # likewise removes "openid" from the scope list and gets no remaining
      # claim-bearing scopes (oidc.rb:134-159).
      account = create_verified_account
      grant   = seed_authorization_code(account_id: account[:id], scopes: 'openid')
      body    = post_token_for_code(grant[:code])
      expect(last_response.status).to eq(200), "Body: #{last_response.body}"

      payload, _h = JWT.decode(
        body.fetch('id_token'),
        rsa_public,
        true,
        algorithm: 'RS256',
        verify_iat: false,
      )
      expect(payload).not_to have_key('email'),
        "openid-only grant leaked email into id_token: #{payload.inspect}"
      expect(payload).not_to have_key('email_verified')

      access_token = body.fetch('access_token')
      get_userinfo(access_token)
      expect(last_response.status).to eq(200), "Body: #{last_response.body}"
      userinfo     = JSON.parse(last_response.body)
      expect(userinfo).not_to have_key('email'),
        "openid-only grant leaked email into /userinfo: #{userinfo.inspect}"
      expect(userinfo['sub']).not_to be_nil # sub is unconditional
    end
  end

  # ─── PKCE method=plain — DB-layer guard (#3232) ─────────────────────────
  describe 'PKCE method=plain' do
    it 'cannot seed a plain-method grant: the oauth_grants_pkce_s256_only ' \
       'CHECK constraint rejects the insert' do
      # rodauth-oauth 1.6.4 gates `code_challenge_method == "plain"` only at
      # /authorize via validate_pkce_challenge_params (oauth_pkce.rb:60-64).
      # At /token the check is check_valid_grant_challenge? (oauth_pkce.rb:
      # 72-85), which still accepts "plain" by comparing challenge==verifier.
      # So a row inserted directly into oauth_grants with
      # code_challenge_method='plain' — by an admin tool, migration helper,
      # or future SSO bridge that bypasses the gem's /authorize handler —
      # would be redeemable at /token.
      #
      # Migration 013 (issue #3232) closes that gap at the data layer: a
      # CHECK constraint permits only S256 or NULL. This spec proves the
      # constraint is the source of truth — the plain grant can never exist,
      # so /token never sees one. If the constraint is ever dropped, this
      # fails loudly rather than the gap reopening silently.
      account        = create_verified_account
      plain_verifier = SecureRandom.urlsafe_base64(48).tr('=', '')

      expect do
        seed_authorization_code(
          account_id: account[:id],
          challenge: plain_verifier, # plain: challenge IS the verifier
          method: 'plain',
        )
      end.to raise_error(
        Sequel::CheckConstraintViolation, /oauth_grants_pkce_s256_only/
      )
    end
  end
end
