# apps/web/auth/config/features/oauth_access_tokens.rb
#
# frozen_string_literal: true

require 'onetime/paseto/oauth_access_token'

module Auth::Config::Features
  # Select one bearer format per registered client. Never negotiate it from
  # /authorize or /token parameters. OIDC ID tokens and JWKS stay on RSA.
  module OAuthAccessTokens
    def self.configure(auth)
      client_ids = ENV.fetch('OAUTH_PASETO_CLIENT_IDS', '').split.freeze
      unless client_ids.empty?
        tokens = Onetime::Paseto::OAuthAccessToken.new(secret: OT.conf.get('site.secret'))
      end

      auth.auth_class_eval do
        define_method(:oauth_paseto_client?) { |id| client_ids.include?(id) }
        define_method(:oauth_paseto_tokens) { tokens }
        private :oauth_paseto_client?, :oauth_paseto_tokens
        prepend OAuthAccessTokens
      end
    end

    private

    # rodauth-oauth 1.6.6.ots1 calls this for both code and refresh grants,
    # before oidc.rb computes the ID token's at_hash over the returned bytes.
    def _generate_jwt_access_token(grant)
      client_id = oauth_application.fetch(oauth_applications_client_id_column)
      grant_id  = grant.fetch(oauth_grants_id_column)
      scope     = grant.fetch(oauth_grants_scopes_column)
      unless oauth_paseto_client?(client_id)
        # Keep the gem's JWT profile and add the grant binding only to
        # access tokens. Overriding jwt_claims would also change ID tokens.
        payload = jwt_claims(grant).merge(scope: scope, grant_id: grant_id)
        return jwt_encode(payload, headers: { typ: 'at+jwt' })
      end

      oauth_paseto_tokens.issue(
        issuer: oauth_jwt_issuer,
        client_id: client_id,
        subject: jwt_subject(grant.fetch(oauth_grants_account_id_column)),
        grant_id: grant_id,
        scope: scope,
        ttl: oauth_access_token_expires_in,
      )
    end

    # The prefix selects the verifier. Only the verified client_id can
    # authorize that format, and a failed verification is terminal.
    def decode_access_token(token = fetch_access_token)
      return unless token.is_a?(String)

      paseto  = token.start_with?(Onetime::Paseto::V4Public::HEADER)
      payload = if paseto
                  oauth_paseto_tokens&.verify(token, issuer: oauth_jwt_issuer, ttl: oauth_access_token_expires_in)
                else
                  super
                end
      return unless payload && payload['client_id'].is_a?(String)
      return unless oauth_paseto_client?(payload['client_id']) == paseto
      return unless payload['grant_id'].is_a?(Integer) && payload['grant_id'].positive?
      return unless payload['scope'].is_a?(String)

      payload
    end

    # /userinfo already filters on application, account, expiry and
    # revocation. Require the exact grant and scopes the bearer came from.
    def resource_owner_params_from_jwt_claims(payload)
      super.merge(
        oauth_grants_id_column => payload.fetch('grant_id'),
        oauth_grants_scopes_column => payload.fetch('scope'),
      )
    end
  end
end
