# lib/onetime/application/auth_strategies/disabled_auth_strategy.rb
#
# frozen_string_literal: true

#
# Refusing stand-in for an account strategy while AUTH_ENABLED=false (#4971),
# and for API keys while API_ENABLED=false.
#
# Otto refuses a request with 401 when its route names a strategy that is not
# registered, before any strategy in the chain runs. A guest-capable chain
# such as `auth=basicauth,noauth` therefore needs a strategy under each name,
# also while accounts or the API are off. This one never authenticates anybody:
#
# - No Authorization header: a plain failure. The chain continues, so noauth
#   accepts the guest, and a chain without noauth answers 401.
# - Authorization header, any scheme: a TERMINAL failure (401). The caller
#   asked to act as an account. Accepting the request as a guest would create
#   a secret with no owner and report success (see BasicAuthStrategy and
#   docs/security/audits/2026-07-29-api.md item 1).
#
# The credential is not examined, so the answer is the same for a valid key,
# a wrong key and an unknown account. No FailureCode is stashed: the 401 makes
# no statement about the credential, and carries no Basic challenge.
#
# A session cookie is not a presented credential. NoAuthStrategy, registered
# with `accounts: false`, decides what a leftover session means.
#
# @see Onetime::Application::AuthStrategies.register_disabled_auth

module Onetime
  module Application
    module AuthStrategies
      class DisabledAuthStrategy < Otto::Security::AuthStrategy
        FAILURE_REASON     = '[AUTH_DISABLED] Account authentication is disabled'
        API_FAILURE_REASON = '[API_DISABLED] The API is disabled on this instance'

        # @param reason [String] what the 401 tells the client
        def initialize(reason: FAILURE_REASON)
          super()
          @reason = reason
        end

        def authenticate(env, _requirement)
          failure(@reason, terminal: !env['HTTP_AUTHORIZATION'].to_s.empty?)
        end
      end
    end
  end
end
