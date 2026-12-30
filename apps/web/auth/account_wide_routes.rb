# apps/web/auth/account_wide_routes.rb
#
# frozen_string_literal: true

#
# Refuses the auth routes that change the whole account, or issue a credential
# for it, when the session is on a custom domain, unless the account was
# created on that domain. The rule is in Onetime::Session::OrganizationScope;
# the Account API applies the same one
# (Logic::OrganizationContext#require_account_wide_session!).
#
# This is about which ACCOUNT the session is for. It does not say which
# sign-in methods a host offers, which is Auth::RestrictTo's question and the
# reason these routes are in its UNGATED_ROUTES.
#

require 'onetime/application/organization_loader'
require 'onetime/session/customer_session_evaluator'

module Auth
  module AccountWideRoutes
    # Rodauth routes, enforced from before_rodauth (config/hooks/restrict_to.rb).
    # Routes this app serves itself call enforce! (routes/identities.rb).
    ROUTES = [
      :change_password,
      :change_login,
      :close_account,
      # The second factor and the recovery codes apply on every host.
      :otp_setup,
      :otp_disable,
      :recovery_codes,
      :two_factor_disable,
      :webauthn_remove,
      # A grant for a relying party names the account, as a bearer token does.
      :authorize,
    ].freeze

    # The other routes of Auth::RestrictTo::UNGATED_ROUTES, listed so that a new
    # one has to be put in one of the two lists (account_wide_routes_spec.rb).
    #
    #   - Sign-in ceremonies, sign-out and confirmations change nothing.
    #   - A passkey registered on a custom domain signs in on that domain only
    #     (config/hooks/webauthn.rb), so webauthn_setup is account-wide only
    #     for an account with no password (see passkey_without_password?).
    #   - unlock_account and verify_login_change need the key from an email.
    #   - The identity-provider endpoints other than authorize use client or
    #     bearer credentials, not the session.
    OTHER_ROUTES = [
      :logout,
      :remember,
      :verify_login_change,
      :confirm_password,
      :unlock_account,
      :unlock_account_request,
      :otp_auth,
      :otp_unlock,
      :recovery_auth,
      :two_factor_auth,
      :two_factor_manage,
      :webauthn_auth,
      :webauthn_auth_js,
      :webauthn_setup,
      :webauthn_setup_js,
      :token,
      :revoke,
      :userinfo,
      :jwks,
    ].freeze

    class << self
      # @param rodauth [Rodauth::Auth]
      # @raise [Onetime::Forbidden]
      def enforce_route!(rodauth)
        return unless ROUTES.include?(rodauth.current_route) || passkey_without_password?(rodauth)
        # An internal request has no host of its own; its caller checked.
        return if rodauth.send(:internal_request?)

        enforce!(rodauth)
      end

      # @param rodauth [Rodauth::Auth]
      # @raise [Onetime::Forbidden]
      def enforce!(rodauth)
        # Without a login the route answers 401 itself.
        return unless rodauth.logged_in?

        return if allowed?(rodauth)

        raise Onetime::Forbidden.new(
          'Sign in on the main site to change this account',
          error_key: 'api.errors.account_wide_action_on_custom_domain',
        )
      end

      # @param rodauth [Rodauth::Auth] with a login
      # @return [Boolean] whether this session may change the whole account
      def allowed?(rodauth)
        env   = rodauth.request.env
        scope = Onetime::Application::OrganizationLoader.session_scope(env)
        !scope.restricted? || scope.account_wide?(session_principal(rodauth, env))
      end

      private

      # The first passkey is also a second factor, asked for on every host. An
      # account with a password confirms that with it. One without has nothing
      # to confirm it with, so it adds passkeys on the main site.
      def passkey_without_password?(rodauth)
        rodauth.current_route == :webauthn_setup && !rodauth.send(:internal_request?) &&
          rodauth.logged_in? && !rodauth.has_password?
      end

      # The account that signed in. The evaluator does not answer the session
      # that the verification link opens as signed in, although Rodauth serves
      # it these routes, so that one is read from its account row.
      def session_principal(rodauth, env)
        principal = Onetime::Session::CustomerSessionEvaluator.evaluate(rodauth.session, env: env).principal
        return principal if principal

        external_id = rodauth.db[:accounts].where(id: rodauth.session_value).get(:external_id).to_s
        external_id.empty? ? nil : Onetime::Customer.find_by_extid(external_id)
      end
    end
  end
end
