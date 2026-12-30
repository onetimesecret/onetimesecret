# lib/onetime/application/auth_strategies/basic_auth_strategy.rb
#
# frozen_string_literal: true

#
# Basic auth strategy - HTTP Basic Authentication.
#
# Routes: auth=basicauth
# Access: Valid API credentials via Authorization header
# User: Customer associated with API credentials
#
# Security: Uses constant-time comparison for both username and API key
# to prevent timing attacks that could enumerate valid usernames.
#
# @see Onetime::Application::AuthStrategies

require_relative 'helpers'

module Onetime
  module Application
    module AuthStrategies
      class BasicAuthStrategy < Otto::Security::AuthStrategy
        include Helpers
        include Onetime::Application::OrganizationLoader

        @auth_method_name = 'basic_auth'

        class << self
          attr_reader :auth_method_name
        end

        def authenticate(env, _requirement)
          # Extract and parse Basic Auth credentials
          credentials = parse_basic_auth_credentials(env)
          return credentials if credentials.is_a?(Otto::Security::Authentication::AuthFailure)

          username, apikey = credentials

          # Load customer by custid (may be nil)
          cust = Onetime::Customer.load_by_extid_or_email(username)

          # Timing attack mitigation:
          # To prevent username enumeration via timing analysis, we ensure that
          # authentication takes the same amount of time whether the user exists or not.
          #
          # Strategy:
          # 1. Use a dummy customer with a real BCrypt hash when user doesn't exist
          # 2. Always perform BCrypt password comparison (expensive operation)
          # 3. Both paths execute identical cryptographic operations
          #
          # The dummy customer has a pre-computed BCrypt hash, so passphrase?()
          # performs the same ~280ms BCrypt comparison for both existing and
          # non-existing users, making timing analysis ineffective.
          target_cust = cust || Onetime::Customer.dummy

          # Validate API key using constant-time comparison (apitoken?)
          valid_credentials = target_cust.apitoken?(apikey)

          # Only succeed if we have a real customer AND valid credentials
          if cust && valid_credentials
            # Suspended accounts are rejected on EVERY access gate, not just
            # sessions, so a suspension takes effect immediately even for API
            # key holders. Mirrors BaseSessionAuthStrategy. Reversible trust &
            # safety state — see Auth::Operations::Customers::SetSuspension.
            #
            # Checked AFTER credential validation so the outcome is only ever
            # observable to someone holding valid credentials (non-enumerating).
            # Marked as a credentialed failure so noauth-capable chains fail
            # closed (401) instead of letting a suspended account proceed
            # anonymously (env passed so a valid session still outranks the
            # rejected header, matching the pre-terminal-AuthFailure behavior).
            # The code says the same thing as the marker, to the same holder.
            if cust.suspended?
              return credentialed_failure('[ACCOUNT_SUSPENDED] Account suspended', env, code: :suspended_credentials)
            end

            OT.ld "[onetime_basic_auth] Authenticated '#{cust.objid}' via API key"

            # Load organization context for API key auth.
            # Use the real Rack session if present; nil for stateless calls.
            # OrganizationLoader guards session access with `if session`.
            session     = env['rack.session']
            org_context = load_organization_context(cust, session, env, session_auth: false)

            # Build complete metadata hash, then splat it into success()
            metadata_hash = build_metadata(env, { auth_type: 'basic' }).merge(
              organization_context: org_context,
            )

            success(
              session: session,  # nil when no Rack session middleware (stateless),
              # SecureSessionHash when session middleware is present.
              # Otto's RouteAuthWrapper never replaces a session a middleware
              # installed (otto 2.13, delano/otto#298) and installs
              # result.session only when env has none; nil leaves env alone.
              # Don't fabricate a fallback {} here - rack-session's
              # commit_session calls .options on the session object.
              user: cust,
              auth_method: self.class.auth_method_name,
              **metadata_hash,
            )
          else
            # Return generic error for both cases:
            # 1. User doesn't exist (cust is nil)
            # 2. Invalid credentials (valid_credentials is false)
            # The timing is identical in both cases due to our mitigation strategy
            #
            # Terminal failure: the request explicitly presented credentials,
            # so Otto's RouteAuthWrapper fails the chain closed (401, not a
            # silent anonymous 200) instead of letting NoAuthStrategy accept it
            # as anonymous — unless a valid session identity outranks the header
            # (env passed). See Helpers#credentialed_failure.
            #
            # One code for the whole rejected-header family (#4469): the
            # unknown-username and wrong-key cases are indistinguishable by
            # design, and the parse failures below share it so a client sees
            # exactly what the message already told it, no more.
            credentialed_failure('[CREDENTIALS_INVALID] Invalid credentials', env, code: :api_key_invalid)
          end
        end

        protected

        # Parse Basic Auth credentials from Authorization header.
        #
        # Extracts and decodes the username:password pair from the HTTP
        # Basic Auth header. Returns a failure AuthResult on any parsing
        # error, or an array [username, apikey] on success.
        #
        # Failure semantics matter for the noauth fallthrough guard:
        # - AUTH_HEADER_MISSING is a plain failure (no credentials were
        #   presented), so anonymous fallthrough on basicauth,noauth chains
        #   remains allowed — that IS the anonymous use of those routes.
        # - Any failure with an Authorization header present (wrong scheme,
        #   malformed payload) is a credentialed failure: the caller tried
        #   to authenticate, so the request must fail closed (401), never
        #   silently proceed anonymous.
        #
        # @param env [Hash] Rack environment
        # @return [Array<String>, Otto::Security::Authentication::AuthFailure] [username, apikey] or failure result
        def parse_basic_auth_credentials(env)
          auth_header = env['HTTP_AUTHORIZATION']
          return failure('[AUTH_HEADER_MISSING] No authorization header') unless auth_header

          unless auth_header.start_with?('Basic ')
            return credentialed_failure('[AUTH_TYPE_INVALID] Invalid authorization type', env, code: :api_key_invalid)
          end

          encoded          = auth_header.sub('Basic ', '')
          decoded          = Base64.decode64(encoded)
          username, apikey = decoded.split(':', 2)

          unless username && apikey
            return credentialed_failure(
              '[CREDENTIALS_FORMAT_INVALID] Invalid credentials format', env, code: :api_key_invalid,
            )
          end

          [username, apikey]
        end
      end
    end
  end
end
