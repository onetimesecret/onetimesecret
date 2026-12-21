# lib/onetime/paseto/oauth_access_token.rb
#
# frozen_string_literal: true

require_relative '../paseto'

module Onetime
  module Paseto
    # OAuth uses the issuer's account subject, granted scope string and
    # grant row ID. API v3 has its own signing key, audience and schema.
    class OAuthAccessToken
      AUDIENCE = 'onetimesecret:oauth:userinfo'

      def initialize(secret:)
        if secret.to_s.length < MIN_SECRET_LENGTH
          raise ArgumentError, "OAUTH_PASETO_CLIENT_IDS requires a SECRET of at least #{MIN_SECRET_LENGTH} characters"
        end

        @key = Key.from_seed(Onetime::KeyDerivation.derive(secret, :oauth_paseto_signing))
      end

      def issue(issuer:, client_id:, subject:, grant_id:, scope:, ttl:, now: Time.now)
        issued_at = now.getutc
        payload   = JSON.generate(
          iss: issuer,
          aud: AUDIENCE,
          sub: subject,
          client_id: client_id,
          grant_id: grant_id,
          scope: scope,
          jti: SecureRandom.urlsafe_base64(16),
          iat: issued_at.iso8601,
          nbf: issued_at.iso8601,
          exp: (issued_at + ttl).iso8601,
        )
        V4Public.sign(@key.private_key, payload, footer: JSON.generate(kid: @key.kid))
      end

      # Rodauth expects a string-keyed payload or nil for an invalid bearer.
      def verify(token, issuer:, ttl:, now: Time.now)
        message, footer = V4Public.verify(@key.public_key, token)
        return unless V4Public.footer_kid(footer) == @key.kid

        payload = JSON.parse(message, max_nesting: 2)
        return unless payload.is_a?(Hash)
        return unless payload['iss'] == issuer && payload['aud'] == AUDIENCE
        return unless payload['grant_id'].is_a?(Integer) && payload['grant_id'].positive?
        return unless %w[sub client_id scope jti iat nbf exp].all? do |name|
          payload[name].is_a?(String) && !payload[name].empty?
        end

        issued_at  = Time.iso8601(payload['iat'])
        not_before = Time.iso8601(payload['nbf'])
        expires_at = Time.iso8601(payload['exp'])
        return unless not_before.between?(issued_at, now) && now < expires_at
        return unless expires_at - issued_at <= ttl

        payload
      rescue Paseto::Error, JSON::ParserError, ArgumentError
        nil
      end
    end
  end
end
