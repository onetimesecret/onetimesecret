# apps/web/auth/config/hooks/omniauth.rb
#
# frozen_string_literal: true

require 'onetime/utils/client_ip'

#
# OmniAuth callback hooks for SSO authentication.
# All hooks are provider-agnostic — they use omniauth_provider/omniauth_email
# from the standard OmniAuth auth hash. Adding new providers requires no
# changes here.
#
# Flow: POST /auth/sso/{provider} → IdP → callback → hooks below → login
# Session sync happens via the standard after_login hook (hooks/login.rb).
#
# See: docs/authentication/omniauth-sso.md (full configuration guide)
# See: features/omniauth.rb (provider registration)
#

require 'cgi'

require 'auth/account_statuses'
require 'onetime/models/custom_domain/sso_signin_outcome'
require_relative 'omniauth_connect'

module Auth::Config::Hooks
  module OmniAuth
    # Leading/trailing Unicode whitespace, for trimming IdP claims.
    # String#strip is ASCII-only; [[:space:]] covers NBSP and friends.
    SURROUNDING_SPACE = /\A[[:space:]]+|[[:space:]]+\z/

    # Trim one raw IdP claim. Non-String input is returned unchanged (never
    # coerced with to_s) so before_omniauth_create_account refuses it as
    # invalid_email — see the omniauth_email doc for why a Hashie::Array claim
    # must not become a String.
    #
    # @param value [Object] the raw claim as the IdP supplied it
    # @return [String, Object] trimmed String claim, or value as given
    def self.trimmed_claim(value)
      return value unless value.is_a?(String)

      value.gsub(SURROUNDING_SPACE, '')
    end

    # True when the IdP supplied no usable value for a claim: absent, or a
    # String that is empty once trimmed. A non-String claim is NOT blank.
    def self.blank_claim?(value)
      value.nil? || (value.is_a?(String) && trimmed_claim(value).empty?)
    end

    # Longest raw claim that is trimmed. More than an address can have, so
    # that a padded one still gets through.
    RAW_EMAIL_CLAIM_MAX_BYTES = 1024

    # Stands for a claim that is no text (a list, an object). Not a String
    # itself, so the guards still refuse it as invalid_email.
    NON_STRING_EMAIL_CLAIM = :non_string_email_claim

    # The email claim, trimmed, or a short placeholder when it is longer than
    # the address of an account can be. The provider chooses the length. Every
    # consumer reads the claim through omniauth_email, some of them inside the
    # gem's write transaction, where a pattern that runs over megabytes keeps
    # the whole auth database waiting. The placeholder is no address, so each
    # check answers invalid_email, and the log shows the size.
    #
    # A claim that is no String gets a placeholder too, whatever its size: the
    # guards and the log lines call to_s on it.
    #
    # @param value [Object] the raw claim as the IdP supplied it
    # @return [String, Symbol, nil] trimmed claim, placeholder, or nil for nil
    def self.bounded_email_claim(value)
      return value if value.nil?
      return NON_STRING_EMAIL_CLAIM unless value.is_a?(String)
      return overlong_email_placeholder(value) if value.bytesize > RAW_EMAIL_CLAIM_MAX_BYTES

      email = trimmed_claim(value)
      return email if email.bytesize <= Onetime::SignupValidation::MAX_EMAIL_BYTES

      overlong_email_placeholder(value)
    end

    def self.overlong_email_placeholder(value)
      "[address of #{value.bytesize} bytes]"
    end
    private_class_method :overlong_email_placeholder

    # Rodauth builds the account from omniauth_email BEFORE the creation guard
    # validates it, and rodauth-omniauth persists it without normalize_login.
    # Canonicalize at the accessor so the domain gates, the account lookup,
    # accounts.email and the Customer email index all see one value. A
    # provider's casing in SQL left the account's Customer unreachable by
    # email (#4726).
    module EmailNormalization
      def omniauth_email
        value = super
        # Keep nil and non-String claims intact so the guards reject them as
        # missing or invalid, rather than coercing an array containing an
        # email into an address.
        return value unless value.is_a?(String)

        OT::Utils.canonical_email(value)
      end
    end

    # The only initiator of a platform Connect is the Connected Identities
    # panel, so a refused initiation sends the user through the SPA's
    # re-authentication view and back to that panel (#4411). Both are SPA
    # routes, root-relative like every other auth redirect in this file.
    CONNECT_PANEL_PATH = '/account/settings/security/connections'
    REAUTH_PATH        = '/reauth'

    # @return [String] the redirect target for a Connect initiation that
    #   lacked recent full re-authentication
    def self.connect_reauth_redirect
      "#{REAUTH_PATH}?redirect=#{CGI.escape(CONNECT_PANEL_PATH)}"
    end

    # Longest failure message copied into a log line or audit event.
    FAILURE_MESSAGE_MAX = 500

    # The exception message an OmniAuth failure carries, made safe to log:
    # one line, valid encoding, at most FAILURE_MESSAGE_MAX characters.
    #
    # Strategy gems build these messages from provider responses — ruby-saml
    # embeds the response's Issuer, Audience values and the unsigned
    # StatusMessage (up to its 250,000-byte cap), OAuth2 gems the token
    # endpoint's error body — so an unauthenticated client who can start a
    # login can choose what lands here. Bounding and flattening it keeps a
    # crafted message from forging log lines or flooding the auth log; the
    # exception CLASS is logged separately and is ours to trust.
    #
    # @param message [String, nil]
    # @return [String]
    def self.loggable_failure_message(message)
      text = message.to_s.scrub('?').gsub(/[[:cntrl:]]+/, ' ')
      return 'No error message' if text.strip.empty?

      text[0, FAILURE_MESSAGE_MAX]
    end

    # The SSO request phase's connect-intent step, called from
    # omniauth_request_validation_phase with the Rodauth instance (the same
    # shape as the helpers in hooks/omniauth_tenant.rb). See that hook's
    # comment for the full security narrative.
    #
    # - Not a connect initiation (anonymous, or connect != 1): delete any
    #   dangling intent and return.
    # - Connect initiation WITHOUT a fresh recent-reauth proof: delete any
    #   dangling intent, log, and redirect to re-authentication (throws :halt).
    # - Connect initiation WITH proof (consumed here): mint the
    #   { account_id, surface, at } intent, plus 'redirect' when the panel's
    #   `redirect` param is a safe internal path (the same validator the
    #   create-account path applies in hooks/account.rb). An absent or
    #   rejected value omits the key, so the callback falls back to the
    #   ordinary login redirect. The value is never logged: redirect targets
    #   are bearer-grade in this codebase (#4305).
    #
    # @param rodauth [Rodauth::Auth] the request's Rodauth instance
    # @return [void]
    def self.capture_connect_intent!(rodauth)
      session = rodauth.session
      sid     = session.id&.public_id
      env     = rodauth.request.env

      unless rodauth.logged_in? && rodauth.request.params['connect'].to_s == '1'
        Onetime::Session::Sidecar.delete(sid, 'sso_connect_intent')
        return
      end

      account_id      = rodauth.session_value
      reauthenticated = Onetime::Session::RecentReauth.satisfied?(
        session,
        env,
        account_id: account_id,
        max_age: Onetime::Session::RecentReauth::CONNECT_MAX_AGE,
      )

      unless reauthenticated
        Onetime::Session::Sidecar.delete(sid, 'sso_connect_intent')
        Auth::Logging.log_auth_event(
          :omniauth_connect_reauth_required,
          level: :warn,
          provider: env['omniauth.strategy']&.name.to_s,
          account_id: account_id,
        )
        rodauth.send(:redirect, connect_reauth_redirect)
      end

      intent             = {
        'account_id' => account_id,
        'surface' => Onetime::Session::Surface.for_env(env),
        'at' => Time.now.utc.to_i,
      }
      return_path        = OT::Utils.internal_path_or_nil(rodauth.request.params['redirect'])
      intent['redirect'] = return_path if return_path

      Onetime::Session::Sidecar.write(sid, 'sso_connect_intent', intent)
    end

    # Keep what the browser sends with an SSO start request out of the session.
    #
    # The start request needs no account, and its parameters have no length
    # limit of their own. By default OmniAuth stores all of them under
    # 'omniauth.params', and the `origin` parameter or else the Referer under
    # 'omniauth.origin'. Google's strategy also stores a `state` parameter in
    # place of the random one. Nothing here reads the first two at the callback:
    # a Connect return path travels in its intent (capture_connect_intent!).
    #
    # Called from omniauth_before_request_phase: after OmniAuth stored the
    # parameters, before it stores the origin and before the strategy makes its
    # state. The strategy is OmniAuth's copy for this request, so the options
    # are assigned, never changed in place.
    #
    # @param session [#delete] the Rack session (or a Hash standing in)
    # @param strategy [OmniAuth::Strategy] the strategy of this request
    # @return [void]
    def self.keep_request_params_out_of_session!(session, strategy)
      session.delete('omniauth.params')
      # An origin that an earlier release stored.
      session.delete('omniauth.origin')

      options                = strategy.options
      options[:origin_param] = false

      overridable = options[:overridable_authorize_options]
      return unless overridable

      options[:overridable_authorize_options] = overridable.reject { |name| name.to_s == 'state' }
    end

    # Whether an SSO sign-in may be linked to an existing account located by
    # its email address: only on the platform surface, only for a provider the
    # operator trusts for that, and only when email_verification_hold is nil
    # and the address of the account was proven or nobody recorded a doubt
    # about it (unproven_address_hold).
    # One predicate for both places that ask, so an account with an accounts
    # row (account_from_omniauth) and a customer record without one
    # (refuse_customer_without_account! below) get the same answer. See
    # account_from_omniauth for why the exception exists. Logs the decision
    # for a trusted provider, linked or held; says nothing otherwise.
    #
    # An accounts row that names no customer record is refused here before the
    # link is logged (refuse_row_without_customer! below, throws :halt).
    #
    # @param rodauth [Rodauth::Auth] the request's Rodauth instance
    # @param normalized_email [String] OT::Utils.normalize_email form
    # @param account [Hash, nil] the accounts row, when there is one
    # @param customer [Onetime::Customer, nil] the customer record, when there
    #   is no accounts row
    # @return [Boolean]
    def self.trusted_email_link?(rodauth, normalized_email, account: nil, customer: nil)
      provider = rodauth.omniauth_provider
      return false unless platform_surface?(rodauth)
      return false unless Onetime.auth_config.trust_email_for_linking?(provider)

      hold          = email_verification_hold(
        info: rodauth.omniauth_info,
        extra: rodauth.omniauth_extra,
        strategy: rodauth.omniauth_strategy,
      )
      refuse_row_without_customer!(rodauth, account) if account && hold.nil?
      recorded_hold = account ? unproven_address_hold(account) : unproven_address_hold({}, customer)
      linked        = hold.nil? && recorded_hold.nil?

      Auth::Logging.log_auth_event(
        linked ? :omniauth_email_linked_trusted_provider : :omniauth_trusted_link_held,
        **{
          level: :warn,
          email: OT::Utils.obscure_email(normalized_email),
          provider: provider,
          hold: hold,
          recorded_hold: recorded_hold,
        }.compact,
      )
      linked
    end

    # Whether an account that a trusted provider finds by its address can be
    # linked only after a sign-in to it. The emailed link is not offered then: it
    # proves the mailbox, and what is in doubt is who opened the account.
    #
    # @param provider [String]
    # @param account [Hash] the accounts row
    # @return [Boolean]
    def self.trusted_link_needs_sign_in?(provider, account)
      Onetime.auth_config.trust_email_for_linking?(provider) && !unproven_address_hold(account).nil?
    end

    # session[:validated_omniauth_domain_id] is set by omniauth_tenant.rb on
    # tenant callbacks only.
    def self.platform_surface?(rodauth)
      rodauth.session[:validated_omniauth_domain_id].nil?
    end

    # The tenant answer to an SSO sign-in whose address already has an
    # account: record the failure for the domain's owner and redirect (throws
    # :halt). account_from_omniauth documents why the tenant surface has no
    # unauthenticated way to link.
    def self.refuse_tenant_email_link!(rodauth)
      if rodauth.respond_to?(:record_tenant_sso_failure)
        rodauth.record_tenant_sso_failure('account', 'tenant_sso_link_unavailable')
      end
      # Mirrors web.login.errors.tenant_sso_link_unavailable.
      rodauth.set_redirect_error_flash 'This identity is not connected to an account on this domain. ' \
                                       'If you can sign in on this domain with an account that belongs to ' \
                                       'this organization, connect it from Connected identities. Otherwise, ' \
                                       'ask an organization owner to invite this SSO identity, or contact support.'
      rodauth.send(:redirect, '/signin?auth_error=tenant_sso_link_unavailable')
    end

    # The operator's half of the refusal below. The findings are the ones the
    # password sign-up names for the same state (before_create_account in
    # hooks/account.rb).
    CUSTOMER_WITHOUT_ACCOUNT_HINT = <<~HINT.strip.freeze
      SSO sign-in refused and nothing was created: a customer record exists
      for this address but no open auth account does. Run every command below
      with AUTHENTICATION_MODE=full exported. Start with
      `bin/ots customers diagnose <external_id>`, using the external_id on
      this line. missing_auth_account: no accounts row exists for the record;
      after a move from simple to full mode,
      `bin/ots customers sync-auth-accounts --run` creates it, and the next
      sign-in is then answered as any other one that finds an existing
      account. On a custom domain that is still a refusal; the ways forward are
      in docs/runbooks/sso-provider-switch.md. A record nobody uses, such as one
      left by a first SSO sign-in that failed part way, can be removed instead
      with `bin/ots customers purge`, and the next sign-in then creates the
      account. account_closed: a closure from before #4819 stopped part way;
      run `bin/ots customers prune-closed-accounts --confirm`, then
      `bin/ots customers finish-closures --confirm`. email_drift: a
      half-completed email change. If the record has another address than the
      one that signed in, the email index is out of date and the record is not
      to be removed: `bin/ots customers doctor --all --repair` corrects it.
    HINT

    # A customer record counts as an existing account, with or without an
    # accounts row. account_from_omniauth looks in SQL only, so a customer
    # that has no row (an install that moved from simple to full mode, before
    # `bin/ots customers sync-auth-accounts --run`; the other causes are listed
    # at before_create_account in hooks/account.rb) reaches account creation,
    # where EnsureCustomerForAccount would link the new row to the record.
    # Only trusted_email_link? allows that; every other sign-in is refused
    # before the row is inserted (throws :halt).
    #
    # The platform answer is not account_exists_link_required: without a row
    # the person has no other way to sign in, and /link-sso has no account to
    # prove a password against. An operator has to create the row. A record that
    # another first SSO sign-in created moments ago is refused too, with the
    # answer that says to try again (first_sign_in_under_way?).
    #
    # find_by_email loads the record, so an email index entry left by a
    # deleted customer refuses nobody. An entry can also lead to a customer
    # with another address (email_index_mismatch in `bin/ots customers doctor`).
    # The provider vouches for this address only, so that one is never linked.
    #
    # after_omniauth_create_account asks again when it finds a record that was
    # not there yet, and passes it. The accounts row is written by then, so the
    # block, which runs before the redirect, rolls the transaction back.
    #
    # @param rodauth [Rodauth::Auth] the request's Rodauth instance
    # @param email [String] the address the account would be created for
    # @param customer [Onetime::Customer, nil] the record, when it is loaded
    # @return [Boolean] whether there is a record and it may be linked
    def self.refuse_customer_without_account!(rodauth, email, customer: nil)
      normalized_email = OT::Utils.normalize_email(email)
      customer       ||= Onetime::Customer.find_by_email(normalized_email)
      return false if customer.nil?
      return true if OT::Utils.same_mailbox?(customer.email, normalized_email) &&
                     trusted_email_link?(rodauth, normalized_email, customer: customer)

      if platform_surface?(rodauth) && first_sign_in_under_way?(customer)
        Auth::Logging.log_auth_event(
          :omniauth_blocked_concurrent_first_sign_in,
          level: :info,
          external_id: customer.extid,
          provider: rodauth.omniauth_provider,
        )
        yield if block_given?
        rodauth.send(:redirect, '/signin?auth_error=sso_failed')
      end

      log_customer_without_account(rodauth, customer, normalized_email, hint: CUSTOMER_WITHOUT_ACCOUNT_HINT)
      yield if block_given?
      redirect_customer_without_account!(rodauth)
    end

    # How long a record without an accounts row can belong to a first SSO
    # sign-in that is still being written, or was rolled back and is about to
    # remove it. Both take well under a second.
    FIRST_SIGN_IN_WINDOW = 60

    # Whether the record is that of another first SSO sign-in, moments ago. It
    # decides on the wording of a refusal and on nothing else: the person is told
    # to try again, and not to call an administrator who would find nothing.
    #
    # @param customer [Onetime::Customer]
    # @return [Boolean]
    def self.first_sign_in_under_way?(customer)
      customer.provisioning_origin.to_s == 'sso_jit' &&
        Familia.now.to_f - customer.created.to_f < FIRST_SIGN_IN_WINDOW
    end

    # The operator's half of the refusal below. Who can sign in to the row is a
    # question for the operator: sync-auth-accounts leaves a row with an SSO
    # identity alone, and --link-account links the row it is given.
    ROW_WITHOUT_CUSTOMER_HINT = <<~HINT.strip.freeze
      Sign-in refused and nothing was written: the accounts row it reached
      (account_id on this line) names no existing customer record, and the
      customer record external_id on this line has the same address. Run every
      command below with AUTHENTICATION_MODE=full exported. Start with
      `bin/ots customers diagnose <external_id>`: has_password,
      external_identities and webauthn_credentials show how people sign in to
      the row. Everybody who can gets the customer record once the two are
      linked, so first make sure that all of it belongs to the owner of the
      record. If it does,
      `bin/ots customers sync-auth-accounts --link-account <account_id> --run`
      links this one row. A password, passkey or identity that is not the
      owner's has to be deleted before that:
      docs/authentication/switching-to-full-mode.md, "Before you link an
      existing row".
    HINT

    # An SSO sign-in reaches a customer record through accounts.external_id and
    # no other way. A row whose external_id is empty, or names a record that is
    # gone, may still have the address of a customer record, and
    # Auth::Operations::SyncSession finds that one for a sign-in with a
    # credential of the account or its mailbox, when external_id is empty. The
    # provider's word is neither, so the sign-in is answered like one that
    # finds a customer record without an accounts row (throws :halt), for every
    # provider: the row may have other ways to sign in, and they would get the
    # record too.
    #
    # Asked as soon as the row is located, by its identity or by the address
    # for a trusted provider: before the row is verified, an identity is
    # written or a session exists. A row whose address no customer record has
    # is not refused; the sign-in makes a new record for it.
    #
    # @param rodauth [Rodauth::Auth] the request's Rodauth instance
    # @param account [Hash] the accounts row
    # @return [void]
    def self.refuse_row_without_customer!(rodauth, account)
      extid = account[:external_id].to_s
      return if !extid.empty? && Onetime::Customer.find_by_extid(extid)

      customer = Auth::Operations::SyncSession.customer_at_address(account[:email])
      return if customer.nil?

      log_customer_without_account(
        rodauth,
        customer,
        OT::Utils.normalize_email(account[:email]),
        account_id: account[:id],
        hint: ROW_WITHOUT_CUSTOMER_HINT,
      )
      redirect_customer_without_account!(rodauth)
    end

    def self.log_customer_without_account(rodauth, customer, email, hint:, **details)
      Auth::Logging.log_auth_event(
        :omniauth_blocked_customer_without_account,
        level: :warn,
        email: OT::Utils.obscure_email(email),
        external_id: customer.extid,
        provider: rodauth.omniauth_provider,
        surface: platform_surface?(rodauth) ? 'platform' : 'tenant',
        diagnostic_hint: hint,
        **details,
      )
    end
    private_class_method :log_customer_without_account

    def self.redirect_customer_without_account!(rodauth)
      refuse_tenant_email_link!(rodauth) unless platform_surface?(rodauth)

      rodauth.send(:redirect, '/signin?auth_error=account_needs_administrator')
    end
    private_class_method :redirect_customer_without_account!

    # The operator's half of a removal that did not happen (below).
    CREATED_CUSTOMER_NOT_REMOVED_HINT = <<~HINT.strip.freeze
      A first SSO sign-in failed and was rolled back, and the customer record
      it had created is still there without an accounts row, so the next
      sign-in with the address is refused. Run every command below with
      AUTHENTICATION_MODE=full exported, starting with
      `bin/ots customers diagnose <external_id>`, using the external_id on
      this line. `bin/ots customers sync-auth-accounts --run` creates the
      missing row. A record nobody uses can be removed instead with
      `bin/ots customers purge`, and the next sign-in then creates the
      account. If the removal stopped part way,
      `bin/ots customers finish-closures --confirm` finishes it.
    HINT

    # Runs when the transaction of a first sign-in was rolled back
    # (after_omniauth_create_account): remove the customer record that sign-in
    # created, and log what became of it. No address in the log line.
    #
    # @param undo [Auth::Operations::UndoCustomerCreation]
    # @param provider [String]
    # @return [void]
    def self.undo_created_customer(undo, provider:)
      outcome = undo.call
      event   = {
        removed: [:omniauth_created_customer_removed, :info],
        linked: [:omniauth_created_customer_linked_elsewhere, :info],
        not_removed: [:omniauth_created_customer_not_removed, :error],
      }[outcome.status]
      return unless event

      name, level = event
      hint        = CREATED_CUSTOMER_NOT_REMOVED_HINT if level == :error
      Auth::Logging.log_auth_event(
        name,
        **{
          level: level,
          external_id: outcome.external_id,
          provider: provider,
          diagnostic_hint: hint,
        }.compact,
        **outcome.details,
      )
    end

    # rubocop:disable Metrics/PerceivedComplexity
    # A long, linear chain of Rodauth hook registrations (mirrors the same
    # inline disable on Hooks::Account.configure). Splitting it would scatter the
    # callback flow across methods and obscure the account_from_omniauth branch
    # order the security model depends on.
    # One Rodauth configuration block per hook file; the hooks it defines
    # are what make the method long.
    def self.configure(auth) # rubocop:disable Metrics/MethodLength
      auth.auth_class_eval do
        prepend Auth::Config::Hooks::OmniAuth::EmailNormalization
        prepend Auth::Config::Hooks::OmniAuthConnect::Callback
      end

      # ========================================================================
      # Resolve the SSO email (#3499 / #3478) — one override, every consumer.
      # ========================================================================
      #
      # Some nonstandard OIDC providers omit `info.email` but supply a `mail`
      # field in extra.raw_info (#3965). Fall back to that field when
      # `info.email` is absent. This is NOT an Entra remedy: Microsoft Entra ID
      # can omit the `email` claim (#3478), and omniauth-entra-id builds
      # raw_info from the token payloads without fetching a directory `mail`
      # attribute, so a missing Entra email claim stays missing here. A
      # missing claim does not establish that the user has no mailbox.
      #
      # SOURCES (see #3499): only these two fields are consulted, and neither
      # is proof of mailbox control:
      #   - info.email             (standard OIDC claim as the strategy maps it)
      #   - extra.raw_info["mail"] (nonstandard provider field)
      # Mutable identifiers (upn, preferred_username) are intentionally
      # NOT used — Microsoft documents them as mutable and unsafe for identity
      # or authorization, so linking on them is an account-takeover vector. The
      # tripwire specs in spec/integration/full/omniauth_missing_email_spec.rb
      # pin that refusal; they must keep passing.
      #
      # WHY OVERRIDE `omniauth_email` RATHER THAN THE INDIVIDUAL HOOKS:
      # rodauth-omniauth registers :omniauth_new_account through
      # auth_private_methods, which GENERATES a zero-arity
      # `_omniauth_new_account` dispatcher that shadows the gem's own
      # `_omniauth_new_account(login)` helper (features/omniauth.rb:173). So
      # configuring `omniauth_new_account` and calling
      # `_omniauth_new_account(resolved)` inside it raises ArgumentError
      # (given 1, expected 0) on every SSO account creation. Overriding the
      # single accessor instead feeds the resolved value to every consumer —
      # account lookup, account creation, and `omniauth_verify_account?`
      # (features/omniauth.rb:152), which the per-hook approach missed.
      #
      # Returns the resolved claim with SURROUNDING WHITESPACE TRIMMED, nil
      # when the IdP supplied neither field. A claim that is too long for an
      # account or is no String gives a placeholder that every check refuses
      # (bounded_email_claim).
      #
      # WHY TRIM HERE AND NOT DOWNSTREAM: this accessor is the value Rodauth
      # INSERTS. omniauth_create_account -> omniauth_new_account ->
      # _omniauth_new_account(omniauth_email) builds {login_column =>
      # omniauth_email} and omniauth_save_account inserts it verbatim
      # (rodauth-omniauth 0.6.2 features/omniauth.rb:117-124, 173-174). Our
      # before_omniauth_create_account guard below validates its OWN stripped
      # copy and never writes back, so a padded claim ("  alice@contoso.com  ")
      # sailed past the guard and then violated the accounts.valid_email CHECK
      # (migrations/001_initial.rb:27 — the pattern excludes spaces from BOTH
      # the local part and the domain) => Sequel::CheckConstraintViolation => a
      # 500 on the callback, exactly the frozen-screen failure #3478 exists to
      # prevent. Padded-but-valid addresses do occur from OIDC IdPs, so trimming
      # at the single accessor fixes every consumer at once — including
      # omniauth_verify_account? (features/omniauth.rb:152), which compares the
      # stored account[login_column] against this value and would otherwise
      # never match for a padded claim.
      #
      # ONLY whitespace is removed here. EmailNormalization (prepended above,
      # so its omniauth_email wraps this one through super) then lowercases
      # and NFC-normalizes a String result (#4726) and passes nil through.
      # Structural validation stays in before_omniauth_create_account, so the
      # nil path keeps the existing #3478 error behaviour unchanged.
      #
      # NON-STRING CLAIMS FAIL CLOSED (no to_s). A multi-valued IdP attribute
      # arrives as a Hashie::Array, and `.to_s` on it yields the *inspect* form
      # '["user@contoso.com"]' — which satisfies both the structural guard below
      # AND the valid_email CHECK, so it would be INSERTED as the account's
      # login: a junk, unreachable account created silently on a 302. Only a
      # String is an email claim; anything else gives a placeholder that is no
      # String (and does not trigger the mail fallback), so the claim.is_a?(String) check
      # in before_omniauth_create_account refuses it as invalid_email rather
      # than the missing_email an absent claim gets.
      #
      # TRIM IS UNICODE-AWARE, deliberately not String#strip: strip removes only
      # ASCII whitespace and NUL, so an NBSP-padded claim (" a@b.com") is
      # NOT stripped, and NBSP is absent from the CHECK's excluded set — it would
      # pass every guard and be stored verbatim as an undeliverable address whose
      # Customer is keyed on the normalized form. [[:space:]] covers the Unicode
      # class, so the trim matches what the comment claims.
      #
      # String keys are correct for both reads: omniauth_auth is an
      # OmniAuth::AuthHash (a Hashie::Mash), which converts nested hashes on
      # assignment and reads indifferently — a strategy that builds raw_info
      # with symbol keys is still found by raw['mail']. Every writer of
      # env['omniauth.auth'] goes through AuthHash (omniauth strategy.rb
      # auth_hash/callback_phase, and the mock path), and rodauth-omniauth only
      # ever reads it, so a plain symbol-keyed Hash cannot reach here. The
      # invariant is pinned directly in the spec rather than through a callback
      # example — AuthHash normalizes keys before this method ever sees them, so
      # no request-level test can distinguish the two access styles.
      # rubocop:disable Lint/NestedMethodDefinition -- Rodauth's auth_class_eval pattern
      auth.auth_class_eval do
        def omniauth_email
          info  = omniauth_info || {}
          claim = Auth::Config::Hooks::OmniAuth.bounded_email_claim(info['email'])
          if Auth::Config::Hooks::OmniAuth.blank_claim?(claim)
            raw   = (omniauth_extra && omniauth_extra['raw_info']) || {}
            claim = Auth::Config::Hooks::OmniAuth.bounded_email_claim(raw['mail'])
          end
          return nil if Auth::Config::Hooks::OmniAuth.blank_claim?(claim)

          claim
        end
      end
      # rubocop:enable Lint/NestedMethodDefinition

      # Normalize email for case-insensitive account lookup.
      # Required because:
      # - SQLite (dev/test) uses case-sensitive string comparison
      # - Redis Customer records require exact email match
      # - IdPs may return emails with different casing than stored
      # Uses NFC normalization and :fold for international email addresses.
      auth.account_from_omniauth do
        normalized_email = OT::Utils.normalize_email(omniauth_email)
        provider         = omniauth_provider

        session_account = resolve_omniauth_connect_account
        next session_account if session_account

        # A claim case folding would rewrite must not locate an account by its
        # folded form (a different address). Skip the email branches;
        # before_omniauth_create_account refuses it as invalid_email.
        next nil unless OT::Utils.fold_stable_email?(omniauth_email)

        # Not authenticated (or logged-in without connect intent): email is the
        # only signal available, so the email-based branches below apply. Locate
        # an existing account by the SAME normalized email each of them uses.
        existing = _account_from_login(normalized_email)

        # ────────────────────────────────────────────────────────────────
        # #3836: opt-in, per-provider, boot-guarded email-based linking
        # ────────────────────────────────────────────────────────────────
        #
        # The H-3 refusal below is correct for the multi-tenant platform: an
        # attacker controlling an IdP that emits a victim's email must not be
        # able to auto-link to the victim's account. But self-hosted
        # single-tenant operators control BOTH OTS and the IdP, so email IS a
        # trustworthy join key for them — and the refusal locks them out.
        #
        # This is the ONE sanctioned exception to "email may LOCATE, only a
        # credential may BIND": an explicit operator declaration (per-provider
        # *_TRUST_EMAIL_FOR_LINKING or global SSO_TRUST_EMAIL_FOR_LINKING) that
        # the IdP is inside the trust boundary. It is scoped to the PLATFORM
        # (env-configured) path only: session[:validated_omniauth_domain_id] is
        # set by omniauth_tenant.rb ONLY on tenant callbacks, so requiring it to
        # be nil excludes the multi-tenant surface by construction.
        #
        # Returning the located account (not nil, not a redirect) makes
        # rodauth-omniauth's _handle_omniauth_callback treat it as the located
        # account and persist the (provider, uid) row via its own upsert — the
        # intended auto-link. The account was located by the SAME normalized
        # email used by H-3, so no widening of the lookup surface occurs.
        #
        # #4688 (RISK-2026-08-14-M01): the operator's trust declaration covers
        # the IdP as a boundary, not a callback in which that IdP says it did
        # NOT verify the address. Consult the same email_verification_hold the
        # JIT path uses: an explicit email_verified: false or, for GitLab, no
        # confirmed_at ('idp_unverified'), or a claim we could not read
        # ('claim_unreadable') skips the auto-link and falls through to the
        # existing-account branch below, exactly as if trust were off. Absence
        # of the claim is not a hold, so providers that never emit it keep
        # linking as before. JIT creation is unaffected: a
        # new account is still created, and after_omniauth_create_account keeps
        # its Customer unverified on the same hold.
        #
        # Such an account is open, and whoever opened it need not own the
        # address. So the same goes for the account found here: when it carries
        # that reason and nobody has proven the address since
        # (unproven_address_hold), it is linked only after a sign-in to it. With
        # a password that is the interstitial below; without one the answer is
        # the H-3 refusal, and no link is mailed. The provider that opened the
        # account still signs in to it, a password reset gives the owner of the
        # mailbox a password, and an operator who verifies the address
        # (`bin/ots customers verify`) makes the account linkable again.
        #
        # before_omniauth_create_account asks the same question for a customer
        # record that has no accounts row, which this lookup cannot see.
        if existing && Auth::Config::Hooks::OmniAuth.trusted_email_link?(self, normalized_email, account: existing)
          next existing
        end

        if existing
          # SECURITY (H-3): reached ONLY when no account_identities row exists
          # for (provider, uid) — `existing` has never linked THIS identity.
          # Returning it would let create_omniauth_identity link the caller's
          # IdP identity to it and log them in → account takeover (an attacker
          # controlling a provider that emits the victim's email is signed in
          # as the victim). Refuse to auto-link by email; require explicit,
          # authenticated linking from account settings instead.
          #
          # This MUST redirect (halt) — returning nil here would fall through to
          # omniauth_create_account (omniauth_create_account? is true), which
          # inserts a row with the duplicate login and violates the unique
          # accounts.email index → 500. redirect halts the callback so we never
          # reach create_omniauth_identity or omniauth_create_account. The
          # domain-validation hook below also runs only on the CREATE path, so
          # the email-link path would bypass it entirely.
          existing_id = existing[account_id_column]

          # ────────────────────────────────────────────────────────────────
          # #3840 Phase 3: sign-in interstitial for PASSWORD-HOLDING accounts.
          # ────────────────────────────────────────────────────────────────
          #
          # A password-holding account CAN prove ownership without a prior
          # session: re-enter the existing password. Instead of dead-ending at
          # the H-3 refusal, mint a single-use challenge snapshotting this
          # callback's (provider, resolved_issuer, uid, email, account id) and
          # redirect to the interstitial, where the password is collected and
          # verified before the (provider, issuer, uid) row is bound
          # (POST /auth/link-sso, apps/web/auth/routes/link_sso.rb). This still
          # honours "email may LOCATE, only a credential may BIND" — the located
          # account is NOT returned here (no auto-link); the credential is proven
          # at the POST.
          #
          # We CANNOT use rodauth.has_password? here: it reads the SESSION
          # account's hash (account ? account_id : session_value), and this branch
          # is the UNAUTHENTICATED path (session_value nil) — it would always be
          # false. Query the located account's hash directly instead, mirroring
          # Rodauth's own password_hash_ds (base.rb) but scoped to existing_id.
          #
          # SURFACE ISOLATION (critical — this guard is NOT redundant): mint ONLY
          # on the PLATFORM surface (session[:validated_omniauth_domain_id] nil). An
          # UNAUTHENTICATED TENANT SSO callback ALSO reaches this email branch:
          # before_omniauth_callback_route (omniauth_tenant.rb) stamps
          # session[:validated_omniauth_domain_id] on EVERY tenant callback, and an
          # unauthenticated caller is not logged in and has no connect intent — so
          # the connect/refuse branches at the top of this hook are skipped and
          # execution falls through to HERE with the tenant key SET. A tenant admin
          # controls their own IdP and can assert ANY email, so WITHOUT this guard
          # the tenant surface would become an unauthenticated, un-lockable
          # password-guessing oracle against arbitrary PLATFORM accounts, and a
          # successful guess would bind the tenant IdP identity onto the victim's
          # platform account — the exact cross-surface takeover #3849 says must stay
          # refused. So gate the mint on the platform surface, matching the trust
          # branch's guard above (session[:validated_omniauth_domain_id].nil?) and
          # the connect branch's tenant refusal. A tenant callback falls through to
          # the H-3 refusal below (no challenge minted, no :omniauth_link_challenge_
          # issued event). Authenticated tenant-surface linking is a deliberate
          # follow-up (#3849).
          # Mint only on the platform surface AND only when the located account has
          # a password to challenge. account_has_challengeable_password? (below) also
          # covers not-yet-migrated Redis-resident passwords so those accounts get
          # the interstitial instead of the H-3 dead-end; see its doc for why that
          # does not weaken anything. SQL-first short-circuit keeps the migrated
          # common case cheap.
          platform_surface = session[:validated_omniauth_domain_id].nil?
          has_password     = platform_surface &&
                             Auth::Config::Hooks::OmniAuth.account_has_challengeable_password?(
                               db[password_hash_table].where(password_hash_id_column => existing_id),
                               normalized_email,
                               provider,
                             )

          if has_password
            challenge = Onetime::SsoLinkChallenge.issue(
              provider: provider,
              issuer: resolved_issuer,
              uid: omniauth_uid,
              email: normalized_email,
              account_id: existing_id,
              # The challenge answers only to the browser session making this
              # callback (SsoLinkChallenge#issued_to?). The password entered at
              # the interstitial proves the account, and only this session
              # proves the IdP identity.
              sid: session.id,
            )
            Auth::Logging.log_auth_event(
              :omniauth_link_challenge_issued,
              level: :warn,
              email: OT::Utils.obscure_email(normalized_email),
              provider: provider,
              issuer: resolved_issuer,
            )
            # Redirect to the SPA interstitial route (served by the Vue app),
            # carrying the single-use token as a path segment.
            redirect "/link-sso/#{challenge.token}"
          elsif platform_surface && !Auth::Config::Hooks::OmniAuth.trusted_link_needs_sign_in?(provider, existing)
            # ────────────────────────────────────────────────────────────────
            # #3840 Phase 4: mailbox-proof linking for PASSWORDLESS accounts.
            # ────────────────────────────────────────────────────────────────
            #
            # The located account has NO challengeable password, so Phase 3's
            # password interstitial cannot help — but a passwordless account CAN
            # still prove ownership: control of its on-file mailbox (the SAME proof
            # magic-link/email_auth uses to authenticate). Email a single-use token
            # to the ON-FILE address and bind (provider, issuer, uid) only when the
            # user clicks it (POST /auth/sso-link-confirm, routes/sso_link_confirm.rb).
            #
            # SECURITY: the token proves MAILBOX control, so it travels ONLY via the
            # emailed link — NEVER in this callback redirect. We redirect the browser
            # to a TOKEN-LESS notice; the token reaches only the on-file inbox. A
            # caller who merely completed an SSO round-trip asserting the victim's
            # email therefore cannot self-consume it. The reverse is closed too: the
            # token answers only in the browser session making this callback, so the
            # victim who opens the mail does not bind the caller's identity. Still
            # honours "email may LOCATE, only a demonstrated credential may BIND" —
            # mailbox control is the credential.
            #
            # PLATFORM-ONLY (the elsif guard, NOT redundant): an unauthenticated
            # TENANT callback also reaches this email branch with
            # session[:validated_omniauth_domain_id] SET (has_password is already
            # gated on the platform surface, so it is false here for tenants). A
            # tenant admin controls their IdP and could otherwise trigger link emails
            # to arbitrary platform addresses, so tenant callbacks fall through to the
            # H-3 refusal below. Tenant linking is authenticated-only: the Connect
            # callback in hooks/omniauth_connect.rb (#3849).
            #
            # TWO email identities here, deliberately NOT interchangeable — DO NOT
            # UNIFY THEM. Both halves are security-load-bearing:
            #   on_file_email (existing[:email], the RAW address of record) is the
            #     DELIVERY target. The mailbox-proof credential must go to the
            #     address WE hold, never to the IdP-asserted string, or the proof
            #     proves nothing.
            #   normalized_email (the token's :email, below) is what the confirm-time
            #     OWNERSHIP RE-CHECK compares against — the check in
            #     operations/confirm_sso_link.rb normalizes the reloaded account email
            #     before the ==. Storing the raw address here would make every legacy
            #     mixed-case row (the rows migrations/007_normalize_customer_emails.rb
            #     exists for) fail that check as a spurious :link_conflict.
            on_file_email = existing[:email]

            # ONE customer load serves BOTH the watermark snapshot and the locale.
            # external_id-first (load_by_extid_or_email), NOT find_by_email: confirm
            # time re-derives the watermark with the SAME external_id-first identifier
            # logic (ConfirmSsoLink#watermark_advanced?), and resolving to a different
            # record than confirm time surfaces as a spurious :link_invalidated with no
            # way forward for the user.
            customer = begin
              custid = existing[:external_id].to_s.empty? ? on_file_email : existing[:external_id]
              Onetime::Customer.load_by_extid_or_email(custid)
            rescue StandardError
              nil
            end

            # ISSUANCE GATE — symmetric with the confirm-time watermark probe.
            #
            # ConfirmSsoLink#watermark_state fails SECURE on an unresolvable Customer:
            # nil → :unreadable → :link_error (409). Confirm re-derives the identifier
            # with the SAME external_id-first logic used above, so a Customer that does
            # not resolve HERE will not resolve THERE either — minting anyway would mail
            # a link that is guaranteed to 409 on every click, forever, with no other way
            # in (this branch is reached only for PASSWORDLESS accounts, so the H-3
            # "sign in with your existing method" recovery does not exist for them).
            #
            # This is not hypothetical: `accounts.email` is citext (case-insensitive
            # compare, case-PRESERVING storage) and migrations/007_normalize_customer_
            # emails.rb is a MANUAL migration that bails on duplicates, so mixed-case
            # rows survive in the field. An external_id-less row stored as
            # 'User@Example.com' probes the Customer email index — whose Redis hash keys
            # ARE case-sensitive (customer.rb:282) and hold only the normalized
            # 'user@example.com' — and misses.
            #
            # Do NOT "fix" this by normalizing the identifier on this side alone: the
            # issue-time and confirm-time identifiers must stay derived identically, or
            # the two sides resolve different records and the drift reappears as a
            # spurious :link_invalidated. Refuse instead — the user gets the actionable
            # H-3 message immediately rather than an unredeemable email — and audit it,
            # because an account row whose Customer cannot be resolved also cannot
            # authenticate app-side (BaseSessionAuthStrategy → CUSTOMER_NOT_FOUND) and
            # needs an operator to reconcile it.
            if customer.nil?
              Auth::Logging.log_auth_event(
                :sso_link_verification_customer_unresolved,
                level: :error,
                email: OT::Utils.obscure_email(on_file_email),
                provider: provider,
                account_id: existing_id,
              )
            elsif existing[:status_id] == Auth::AccountStatuses::UNVERIFIED
              # ConfirmSsoLink refuses an account that is still unverified, so no
              # link is sent. The browser gets the answer a verified account
              # gets, which must not show the status: the same notice, and the
              # refusal below where no mail could be sent to the address.
              Auth::Logging.log_auth_event(
                :sso_link_verification_withheld_unverified,
                level: :warn,
                email: OT::Utils.obscure_email(on_file_email),
                provider: provider,
                account_id: existing_id,
              )
              if Auth::Config::Hooks::OmniAuth.sso_link_mail_deliverable?(on_file_email)
                redirect '/signin?auth_notice=link_verification_sent'
              end
            else
              # Snapshot the account's credential watermark so ANY later credential
              # change (password set/reset/change stamps Customer#last_password_update
              # via UpdatePasswordMetadata) invalidates this token at consume time.
              # Independent fallback (0) — a failure to read the watermark must not
              # silently default the locale, or vice versa.
              watermark = begin
                customer.last_password_update.to_i
              rescue StandardError
                0
              end

              verification = Onetime::SsoLinkVerification.issue(
                provider: provider,
                issuer: resolved_issuer,
                uid: omniauth_uid,
                # NORMALIZED, not on_file_email — see the do-not-unify note above (the
                # confirm-time ownership re-check compares the normalized form).
                email: normalized_email,
                account_id: existing_id,
                # Only this session may use the token
                # (SsoLinkSessionBinding#issued_to?).
                sid: session.id,
                password_watermark: watermark,
              )

              locale = begin
                loc = customer.locale
                loc.to_s.strip.empty? ? OT.default_locale : loc
              rescue StandardError
                OT.default_locale
              end

              # Deliver to the ON-FILE address. Auth-critical → fail CLOSED, where
              # "sent" must mean SENT: deliver_sso_link_verification (below) performs
              # the send in a way whose outcome this call site can actually observe,
              # and documents why Publisher's return value cannot answer that. Both
              # shapes of failure — a raise AND a "returned without dispatching
              # anything" — consume the just-issued token and fall through to the H-3
              # refusal, rather than telling the user to check an inbox that got no
              # mail while the token lives out its TTL orphaned.
              link_email = {
                email_address: on_file_email,
                confirm_url: "#{base_url}/sso-link-confirm/#{verification.token}",
                provider: provider,
                baseuri: base_url,
                display_domain: public_display_domain,
                locale: locale,
              }

              delivery_error = nil
              sent           = begin
                Auth::Config::Hooks::OmniAuth.deliver_sso_link_verification(link_email)
              rescue StandardError => ex
                delivery_error = ex.message
                false
              end

              if sent
                Auth::Logging.log_auth_event(
                  :sso_link_verification_issued,
                  level: :warn,
                  email: OT::Utils.obscure_email(on_file_email),
                  provider: provider,
                  issuer: resolved_issuer,
                  account_id: existing_id,
                )
                # TOKEN-LESS informational redirect — the token is only in the email.
                # Halts, so everything below is the NOT-sent path.
                redirect '/signin?auth_notice=link_verification_sent'
              end

              # Not sent — either a raise or a "returned without dispatching
              # anything". One audit event for both shapes.
              Auth::Logging.log_auth_event(
                :sso_link_verification_send_FAILED,
                level: :error,
                email: OT::Utils.obscure_email(on_file_email),
                provider: provider,
                error: delivery_error || 'not dispatched (suppressed, delivery disabled, blocked by the demo mail policy, or nothing sent)',
              )

              # Delivery failed → do not leave an un-notified token live; fall through.
              verification.delete!
            end
          end

          # SSO-only account, tenant surface (or platform mailbox delivery failed,
          # or the account's Customer did not resolve so no redeemable link could
          # be minted, or a trusted provider needs a sign-in to the account first)
          # → UNCHANGED H-3 refusal.
          #
          # The two surfaces dead-end for DIFFERENT reasons and get different
          # codes, because only one of them has a self-service way out:
          #
          # - PLATFORM: recovery exists (Phase 2, shipped). Sign in with the
          #   existing method, then connect the IdP from account settings
          #   (Connected Identities) — the authenticated connect branch at the
          #   top of this hook binds it.
          #
          # - TENANT: no UNAUTHENTICATED recovery, by design. The proof paths
          #   that locate an account by email (password interstitial, mailbox
          #   proof, trusted-IdP email) stay platform-only because a tenant
          #   admin controls their IdP's assertions, so a tenant-issuer
          #   identity must never be bound to an account located by email.
          #   Authenticated linking on a tenant host exists (#3849): sign in
          #   on this domain, open Connected Identities, re-authenticate, and
          #   the Connect callback (hooks/omniauth_connect.rb) binds it after
          #   the surface, membership and ownership gates. That path needs a
          #   session on this host, which a restrict_to=sso tenant may not
          #   offer, so the flash keeps the org-owner invite / support route.
          Auth::Logging.log_auth_event(
            :omniauth_link_refused_existing_account,
            level: :warn,
            email: OT::Utils.obscure_email(normalized_email),
            provider: provider,
            surface: platform_surface ? 'platform' : 'tenant',
          )
          if platform_surface
            set_redirect_error_flash 'An account with this email already exists. ' \
                                     'Sign in with your existing method, then link SSO from account settings.'
            redirect '/signin?auth_error=account_exists_link_required'
          end

          Auth::Config::Hooks::OmniAuth.refuse_tenant_email_link!(self)
        end

        # Genuinely new email → allow JIT create (subject to the domain checks
        # in before_omniauth_create_account below).
        nil
      end

      # A sign-in with an identity that is linked already.
      auth.account_from_omniauth_identity do
        located = super()
        if located
          Auth::Config::Hooks::OmniAuth.refuse_row_without_customer!(self, located)
          # Before the account is verified on the provider's word or its
          # identity is written. before_login asks again.
          unless Auth::Config::Hooks::OmniAuth.platform_surface?(self)
            @account = located
            Auth::Config::Hooks::Login.refuse_non_member_on_custom_domain!(self)
          end
        end
        located
      end

      # ========================================================================
      # JSON Mode Override for OmniAuth — now centralized
      # ========================================================================
      #
      # OmniAuth's `omniauth_prefix` paths are exempted from `only_json? true`
      # by Auth::Config::JsonMode (apps/web/auth/config/json_mode.rb). It is
      # the single owner of the only_json? setter because rodauth's
      # def_auth_value_method REPLACES rather than chains, so any per-hook
      # `only_json?` block here would silently clobber others (e.g., OAuth's).

      # ========================================================================
      # Post-Connect Return Path
      # ========================================================================
      #
      # The gem finishes a callback with `login('omniauth')`, whose
      # _login_response redirects to `saved_login_redirect || login_redirect`
      # (rodauth 2.45 features/login.rb). A completed Connect must return to
      # the Connected Identities panel it started from, not the dashboard, so
      # this override answers with the intent's validated `redirect` when
      # bind_omniauth_connect_identity (hooks/omniauth_connect.rb) remembered
      # one. Every other login — plain SSO sign-in, password, magic link —
      # falls through to Rodauth's own value via super. Refusals never reach
      # this method: they redirect to /signin?auth_error=... before login runs.
      #
      # Explicit `super()`: Rodauth config blocks become define_method bodies,
      # where implicit-argument super is not allowed.
      auth.login_redirect do
        omniauth_connect_redirect || super()
      end

      # ========================================================================
      # ⚠️  CRITICAL: CSRF Bypass for OmniAuth Routes - DO NOT REMOVE
      # ========================================================================
      #
      # CSRF protection operates at two layers here:
      #
      #   1. Rack::Protection::AuthenticityToken (Rack middleware)
      #      - Configured in: lib/onetime/middleware/security.rb
      #      - Uses 'shrimp' parameter name, stores token in session[:csrf]
      #      - Skipped for /auth/sso/* via allow_if callback
      #
      #   2. Rodauth's route_csrf plugin (application layer)
      #      - Auto-loaded when plugin :rodauth is called
      #      - Uses different token format than Rack::Protection
      #      - Runs during omniauth_request_validation_phase
      #
      # WHY THIS HOOK EXISTS:
      # The default omniauth_request_validation_phase calls `check_csrf if check_csrf?`
      # which invokes route_csrf validation. This FAILS because:
      #   - Rack::Protection is skipped → no token in session[:csrf]
      #   - route_csrf tries to decode nil → "encoded token is not a string"
      #
      # OAuth's state parameter provides CSRF protection for the SSO flow:
      #   1. Request phase: OmniAuth generates random state, stores in session
      #   2. Callback phase: Provider returns state, OmniAuth validates match
      #
      # WHAT HAPPENS IF YOU REMOVE THIS HOOK:
      # SSO login breaks immediately with error:
      #   "Roda::RodaPlugins::RouteCsrf::InvalidToken: encoded token is not a string"
      #
      # See: https://github.com/janko/rodauth-omniauth (request validation docs)
      # See: lib/onetime/middleware/security.rb (Rack::Protection config)
      #
      auth.omniauth_request_validation_phase do
        # ⚠️  DO NOT call check_csrf / check_csrf? here.
        #
        # The default body is `check_csrf if check_csrf?`. Re-introducing it
        # breaks SSO with "encoded token is not a string" (Rack::Protection is
        # skipped for /auth/sso/*, so session[:csrf] is absent and route_csrf
        # decodes nil). OAuth's state parameter provides CSRF protection instead.
        #
        # ────────────────────────────────────────────────────────────────
        # #3840 Phase 2: CAPTURE account-bound CONNECT INTENT (the ONE thing
        # this block may do — it does NOT validate CSRF).
        # ────────────────────────────────────────────────────────────────
        #
        # This hook runs during the SSO REQUEST phase (POST /auth/sso/:provider),
        # BEFORE the redirect to the IdP — verified in rodauth-omniauth 0.6.2 /
        # omniauth 2.2.0 (strategy.rb request_call:171 and strategy/test_mode.rb
        # mock_request_call:24 both run request_validation_phase, and it runs
        # inside omniauth_run's set_omniauth_session so `session` is the Rodauth
        # session). Since 2.2.0 it runs before OmniAuth writes omniauth.params
        # to the session, not after; this block does not read that key. It has
        # access to request.params and session.
        #
        # The Connected Identities panel initiates the connect flow with the form
        # field connect=1; a plain sign-in does NOT send it. When a LOGGED-IN
        # caller initiates a connect, stash an ACCOUNT-BOUND intent nonce (the
        # session account id, not a bare boolean) so the callback can verify the
        # SAME account that initiated is the one being bound. The callback
        # (account_from_omniauth) consumes and deletes it.
        #
        # WHY THIS EXISTS (security): logged_in? alone is NOT connect intent.
        # Tabs share cookies, so without this an ordinary second-tab / shared-
        # browser SSO sign-in arriving on an already-authenticated session would
        # be routed through the bind path and permanently attach the arriving IdP
        # identity to the session account. CSRF/state proves "this browser
        # initiated a request"; this nonce proves "this browser initiated a
        # CONNECT for THIS account".
        #
        # SINGLE-USE (#3859): the nonce is a SHORT-TTL SIDECAR KEY
        # (sidecar:<sid>:sso_connect_intent, ~5 min — one IdP round-trip; see
        # Onetime::Session::Sidecar::FIELDS), not a session-blob field, so an abandoned
        # connect needs no cleanup — the key expires whatever the browser does
        # next. The else branch closes the residual in-TTL window: every SSO
        # callback's flow passes through this request phase first (it mints the
        # state the callback validates), so deleting on a non-connect initiation
        # deterministically kills a nonce left dangling by an abandoned connect
        # before a plain (connect=0) callback could consume it. A failed write
        # fails closed: no intent → the callback never binds.
        #
        # RECENT FULL RE-AUTHENTICATION (#4411, epic #4408): an authenticated
        # session plus connect=1 is intent, not proof. Attaching a login
        # identity is a change to the account's authenticators, so the intent
        # is minted ONLY when the session carries a fresh, single-use
        # Onetime::Session::RecentReauth proof for THIS account on THIS surface —
        # `Onetime::Session::RecentReauth.satisfied?` is the one gate, and it CONSUMES
        # the proof (one ceremony authorizes one Connect initiation; a
        # concurrent or later initiation on the same proof is refused). The
        # proof is only ever recorded by a completed local ceremony (password
        # or WebAuthn primary plus every MFA factor the account requires):
        # a magic-link login, an SSO callback, or a password step that
        # stopped short of required MFA never records one, so none of them
        # can reach the write below. A remembered session
        # (Onetime::Session::RememberMe) is the session its login created, not one
        # restored from a credential; it holds only the proof that login
        # recorded, on the same clock.
        #
        # Refusal is a redirect to the re-authentication view, which returns
        # the user to the Connected Identities panel on success; the user then
        # re-initiates the connect. Nothing is minted on refusal (a dangling
        # intent from an earlier initiation is deleted), so the callback that
        # follows an abandoned refusal can only take the no-intent path.
        #
        # The intent carries the account id AND the surface descriptor the
        # gate verified, so the callback can refuse a surface-mismatched
        # intent positively instead of relying on the router alone.
        Auth::Config::Hooks::OmniAuth.capture_connect_intent!(self)
      end

      # Runs after OmniAuth stored the request parameters in the session and
      # before the strategy's own request phase.
      auth.omniauth_before_request_phase do
        Auth::Config::Hooks::OmniAuth.keep_request_params_out_of_session!(session, omniauth_strategy)
      end

      # NOTE: before_omniauth_callback_route is OWNED by omniauth_tenant.rb
      # (hooks don't chain; a second definition here would be clobbered — or
      # worse, clobber the tenant validation). The :omniauth_callback_start
      # logging that used to live here moved into that hook.

      # ========================================================================
      # HOOK: Before OmniAuth Account Creation - Domain Validation
      # ========================================================================
      #
      # USER JOURNEY CONTEXT:
      # This hook fires BEFORE Rodauth creates a new account for an SSO user.
      # Used to enforce domain restrictions for SSO signups.
      #
      # RESOLUTION ORDER:
      # 1. Per-domain SignupConfig (if custom domain and config enabled)
      # 2. Global allowed_signup_domains config (fallback)
      #
      # CONFIGURATION:
      # Per-domain: Configure via CustomDomain::SignupConfig
      # Global: Set via ALLOWED_SIGNUP_DOMAIN environment variable (comma-separated)
      #
      auth.before_omniauth_create_account do
        claim = omniauth_email
        email = claim.to_s.strip.downcase

        if email.match?(/\A[[:space:]]*\z/)
          Auth::Logging.log_auth_event(
            :omniauth_missing_email,
            level: :warn,
            provider: omniauth_provider,
          )
          record_tenant_sso_failure('account', 'missing_email') if respond_to?(:record_tenant_sso_failure)
          redirect '/signin?auth_error=missing_email'
        end

        # Reject present but malformed emails, distinct from policy rejection:
        # an address longer than an account can have, and
        # any shape the accounts.valid_email CHECK
        # constraint would reject (internal spaces, comma/semicolon in either
        # part, a dotless domain, etc. — see SignupValidation::VALID_EMAIL_PATTERN).
        # Redirect with a stable error code so Login.vue can show a localized
        # message — matches the email_auth/omniauth_on_failure convention.
        # Inline JSON via throw_error_status was clobbered by omniauth_on_failure,
        # collapsing the specific code into the generic sso_failed. Failing here
        # (rather than letting a claim the CHECK rejects fall through to account
        # creation, which 500s as Sequel::CheckConstraintViolation) keeps the
        # user on a localized error instead of a frozen screen (#3478, #3971).
        # A claim normalize_email's case folding would rewrite (ß -> ss) is
        # refused here too: it would be judged, matched and indexed under an
        # address the IdP did not assert (OT::Utils.fold_stable_email?).
        unless claim.is_a?(String) && Onetime::SignupValidation.structurally_valid_email?(email) &&
               OT::Utils.fold_stable_email?(email)
          Auth::Logging.log_auth_event(
            :omniauth_invalid_email,
            level: :warn,
            email: OT::Utils.obscure_email(email),
            provider: omniauth_provider,
          )
          record_tenant_sso_failure('account', 'invalid_email') if respond_to?(:record_tenant_sso_failure)
          redirect '/signin?auth_error=invalid_email'
        end

        # TENANT SURFACE: where the verified-email-domain rule is on, the
        # address must lie inside a domain the tenant organization has proven
        # it owns (RISK-2026-10-10-01, #4734). The rule is opt-in: the install
        # setting or the domain's own SSO setting turns it on
        # (SsoConfig#verified_email_domain_requirement), and both default to
        # off. The tenant allowlist has already passed in
        # before_omniauth_callback_route, but it is the tenant's own choice
        # (empty is allow-all) and judges an `email` claim the tenant's IdP
        # asserts, so without this rung a tenant IdP could mint a verified
        # canonical-pool account for any unregistered address, and the address
        # owner's later password reset or magic link would share that account
        # with the tenant identity. That is the state of a domain with the
        # rule off; such a creation is logged (outcome: :allowed).
        # Runs here, on the create path only: an identity already bound to an
        # account keeps signing in (hooks/login.rb logs the ones outside the
        # proven set), and authenticated linking binds to the session's own
        # account. session[:validated_omniauth_domain_id] is set only on
        # tenant callbacks, so the platform surface is excluded by construction.
        if (tenant_domain_id = session[:validated_omniauth_domain_id])
          Auth::Config::Hooks::OmniAuthTenant.enforce_tenant_verified_email_domain!(
            tenant_domain_id,
            email,
            self,
            provider: omniauth_provider,
            sso_config: request.env['onetime.tenant_sso_config'],
          )
        end

        # Get display_domain from DomainStrategy middleware (already in env)
        display_domain = request.env['onetime.display_domain']

        # Use shared validation module for per-domain + global fallback
        unless Onetime::SignupValidation.valid_signup_email?(
          email,
          display_domain: display_domain,
          custom_domain_lookup: request.env[Onetime::CustomDomain::Lookup::ENV_KEY],
          domain_strategy: request.env['onetime.domain_strategy'],
        )
          Auth::Logging.log_auth_event(
            :omniauth_domain_rejected,
            level: :warn,
            email: OT::Utils.obscure_email(email),
            domain: email.split('@').last,
            display_domain: display_domain,
            provider: omniauth_provider,
          )
          # Generic error code — don't reveal which domains are allowed.
          record_tenant_sso_failure('account', 'domain_not_allowed') if respond_to?(:record_tenant_sso_failure)
          redirect '/signin?auth_error=domain_not_allowed'
        end

        Auth::Logging.log_auth_event(
          :omniauth_domain_validated,
          level: :debug,
          email: OT::Utils.obscure_email(email),
          display_domain: display_domain,
          provider: omniauth_provider,
        )

        # Last, after every policy check: a Customer record still marked as
        # closing under this address (#4830) is finished here, before
        # rodauth-omniauth inserts the accounts row, as before_create_account
        # does for a password sign-up. Once the row exists, a closure that
        # cannot be finished leaves it with no Customer and the SSO identity
        # attached, which cannot sign in and blocks every later sign-up with
        # the address. Refused here, the sign-in leaves nothing behind, and a
        # retry once the marker is 15 minutes old finishes the closure.
        unfinished = Auth::Operations::EnsureCustomerForAccount.finish_leftover_closure(email)
        if unfinished
          Auth::Logging.log_auth_event(
            :omniauth_blocked_interrupted_closure,
            level: :error,
            email: OT::Utils.obscure_email(email),
            external_id: unfinished.extid,
            provider: omniauth_provider,
          )
          record_tenant_sso_failure('account', 'account_closing') if respond_to?(:record_tenant_sso_failure)
          redirect '/signin?auth_error=account_closing'
        end

        # After the closure above, so a record it finished is gone by now.
        @customer_link_trusted = Auth::Config::Hooks::OmniAuth.refuse_customer_without_account!(self, email)
      end

      # ========================================================================
      # HOOK: After OmniAuth Account Creation
      # ========================================================================
      #
      # USER JOURNEY CONTEXT:
      # This hook fires after Rodauth creates a new account for an SSO user.
      # Similar to after_create_account, but specific to OmniAuth flow.
      #
      auth.after_omniauth_create_account do
        Auth::Logging.log_auth_event(
          :omniauth_account_created,
          level: :info,
          account_id: account_id,
          email: OT::Utils.obscure_email(account[:email]),
          provider: omniauth_provider,
        )

        # Capture the signup domain so it can be set on the new Customer in a
        # single write (instead of save-then-update). Lookup is cheap and pure;
        # leave it outside safe_execute so failures still surface.
        display_domain   = request.env['onetime.display_domain']
        custom_domain    = display_domain ? Onetime::CustomDomain::Lookup.for(request.env).record : nil
        signup_domain_id = custom_domain&.identifier

        # ────────────────────────────────────────────────────────────────
        # Verified state for the JIT-provisioned Customer (#3973)
        # ────────────────────────────────────────────────────────────────
        #
        # EnsureCustomerForAccount defaults to verified: false because that is the
        # PASSWORD signup shape — Rodauth's after_verify_account flips the flag
        # when the emailed link is followed. A JIT SSO account never traverses
        # that flow, so the Customer mirror stayed unverified forever while its
        # Rodauth account was already open. That mismatch is not cosmetic: an
        # unverified Customer fails every account_verified? check, owner
        # notifications among them (Customer#notifiable?). The stamp is not
        # what unlocks an elevated role, though: has_system_role?
        # (authorization_policies.rb) returns false on
        # `!cust.mailbox_verified?` BEFORE it reads the role field, and 'sso'
        # is not in MAILBOX_VERIFIED_BY, so an SSO-provisioned colonel still
        # needs mailbox proof (operator verify; policy in #4735) before it
        # can exercise the role.
        #
        # THE GATE — all three must hold, and nothing else is consulted:
        #
        #   1. We are inside after_omniauth_create_account. This hook fires
        #      only on SSO JIT provisioning (the same call that stamps
        #      provisioning_origin: 'sso_jit'), never on password signup and
        #      never on login.
        #   2. Rodauth has ALREADY persisted this account at
        #      AccountStatuses::VERIFIED. rodauth-omniauth 0.6.2 stamps
        #      account_open_status_value in _omniauth_new_account and commits it
        #      in omniauth_save_account, both of which run BEFORE this hook
        #      (omniauth_create_account), so the read below reports the auth
        #      store's own decision rather than making a new one. If a
        #      deployment opens SSO accounts unverified (or skip_status_checks?
        #      is on) the read is not VERIFIED and the Customer stays
        #      unverified — exactly the pre-fix behaviour.
        #   3. The IdP did not EXPLICITLY assert email_verified: false (for
        #      GitLab: did report a confirmed_at), and the claim could be read
        #      at all (email_verification_hold is nil).
        #
        # This only mirrors an auth-store fact onto the Customer record; it
        # grants nothing the accounts row does not already grant. It also
        # cannot reach a non-SSO account, which is why there is deliberately NO
        # login-path reconcile: on login a bare status check is worthless
        # because with verify_account disabled every ordinary password account
        # is VERIFIED too. Records that already drifted are handled by
        # `bin/ots customers doctor --repair` (:sso_customer_unverified).
        #
        # When gate 3 withholds the stamp, the REASON is persisted on the
        # Customer as verification_hold. The doctor has no auth hash to
        # consult, so without it the :sso_customer_unverified repair would
        # later "heal" a deliberately-unverified record to verified. With it,
        # the doctor reports the record for manual verification instead.
        account_status    = db[:accounts].where(id: account_id).get(:status_id)
        verification_hold = Auth::Config::Hooks::OmniAuth.email_verification_hold(
          info: omniauth_info,
          extra: omniauth_extra,
          strategy: omniauth_strategy,
        )
        sso_verified      = account_status == Auth::AccountStatuses::VERIFIED && verification_hold.nil?

        if verification_hold
          Auth::Logging.log_auth_event(
            :omniauth_verification_held,
            level: :info,
            account_id: account_id,
            provider: omniauth_provider,
            hold: verification_hold,
          )
        end

        # Create Customer record (same as regular signup)
        ensure_customer = Auth::Operations::EnsureCustomerForAccount.new(
          account_id: account_id,
          account: account,
          db: db,
          provisioning_origin: 'sso_jit',
          signup_domain_id: signup_domain_id,
          verified: sso_verified,
          verified_by: sso_verified ? 'sso' : nil,
          verification_hold: verification_hold,
        )

        # This hook runs inside the transaction that writes the accounts row
        # and, after the hook, the identity. A rollback undoes those two and
        # not the customer record in Redis, which would then have no accounts
        # row and make the next sign-in refused. So this sign-in removes the
        # record, if it created one.
        provider      = omniauth_provider
        undo_creation = Auth::Operations::UndoCustomerCreation.new(db: db, email: account[:email]) do
          ensure_customer.created_customer
        end
        db.after_rollback { Auth::Config::Hooks::OmniAuth.undo_created_customer(undo_creation, provider: provider) }

        customer = Onetime::ErrorHandler.safe_execute(
          'create_customer_omniauth',
          account_id: account_id,
          provider: omniauth_provider,
        ) do
          ensure_customer.call
        end

        # No record, or one that could not be linked to the account. A new
        # account is kept only together with its customer record. The error is
        # in the log line of safe_execute. The person can try again at once.
        unless customer.is_a?(Onetime::Customer)
          db.rollback_on_exit
          record_tenant_sso_failure('account', 'sso_failed') if respond_to?(:record_tenant_sso_failure)
          redirect '/signin?auth_error=sso_failed'
        end

        # A record that was there already is linked only when
        # before_omniauth_create_account let it through. This one was written
        # after that check, so it gets the same check now. It can be the record
        # of another first sign-in with the address, which was rolled back and
        # has not removed it yet. Before the domain is consumed below, which
        # tells a tenant callback from a platform one.
        unless ensure_customer.created_customer || @customer_link_trusted
          Auth::Config::Hooks::OmniAuth.refuse_customer_without_account!(
            self, account[:email], customer: customer
          ) { db.rollback_on_exit }
        end

        # The new row is verified on the provider's word. A record whose
        # address nobody had verified is linked like an unverified account is
        # opened (features/omniauth.rb): without what it had until now. When
        # that fails, this raises and the row is rolled back.
        # 'autoverify' counts as verified: not checking addresses was a choice there, and ordinary customers have it.
        unless ensure_customer.created_customer || customer.account_verified?
          Auth::Operations::DiscardUnprovenCredentials.call(
            db: db, account: account, customer: customer, except_session_id: session.id&.public_id,
          )

          # The record is marked verified by 'sso' as well, as there. Here it is
          # after the commit, since a rollback further down would not undo it in
          # Redis. An un-verify by an operator between the commit and this write
          # would leave the row unverified and the record verified. The next SSO
          # sign-in is refused or verifies the row, so that gives no access.
          if sso_verified
            db.after_commit do
              Onetime::ErrorHandler.safe_execute('verify_sso_customer', account_id: account_id) do
                customer.clear_unverified_expiration!
                Auth::Operations::SetCustomerVerification.record_sso_verification(customer, account[:email])
              end
            end
          end
        end

        # Organization assignment for new SSO accounts.
        #
        # MUTUALLY EXCLUSIVE paths — tenant SSO users join the tenant org,
        # canonical SSO users get a default workspace. Never both.
        #
        # Consuming domain_id here ensures after_login sees nil and skips for
        # new accounts — preventing a redundant idempotent call.
        domain_id = consume_validated_omniauth_domain_id

        if domain_id
          # Tenant domain SSO → join the domain's organization only
          Onetime::ErrorHandler.safe_execute(
            'join_domain_organization_omniauth',
            external_id: customer.extid,
            domain_id: domain_id,
          ) do
            address_hold = Auth::Config::Hooks::OmniAuth.invited_address_hold(
              account, customer, current_hold: verification_hold
            )

            # The join uses up a pending invitation for the address, unless
            # the address is in doubt.
            unless address_hold
              organization = Onetime::CustomDomain.find_by_identifier(domain_id)&.primary_organization
              undo_creation.keep_invitation(
                Onetime::OrganizationMembership.find_pending_by_email(organization, customer.email),
              )
            end

            Auth::Operations::JoinDomainOrganization.new(
              customer: customer,
              domain_id: domain_id,
              address_hold: address_hold,
              ownership_generation: omniauth_identity_scope_generation,
              sso_config: request.env['onetime.tenant_sso_config'],
            ).call
          end

          # IMPORTANT: Do NOT create a fallback workspace here.
          #
          # If JoinDomainOrganization failed, the user authenticated via
          # tenant-domain SSO to join a *specific* organization. Creating
          # an unrelated personal workspace would:
          #   1. Leave them outside the org they intended to join
          #   2. Give them a full account with no org affiliation
          #   3. Bury the join failure — no one investigates
          #
          # The correct response is to fail visibly so the org admin
          # and ops can diagnose why the join didn't stick.
          #
          # The account is not kept: without an identity and a membership
          # the next sign-in would find it by its address and be refused.
          # The redirect alone would commit it. The rollback removes the
          # customer as well (undo_creation above), so a retry starts over.
          if customer.organization_instances.to_a.empty?
            OT.le '[omniauth] CRITICAL: Tenant SSO join produced no org membership ' \
                  "for #{customer.external_identifier} (domain_id=#{domain_id}). " \
                  'The new account is rolled back — admin must investigate why the join failed.'
            db.rollback_on_exit
            Onetime::CustomDomain::SsoSigninOutcome.record_failure!(
              domain_id,
              stage: 'account',
              code: 'org_join_failed',
              config: request.env['onetime.tenant_sso_config'],
              provider_type: request.env['onetime.tenant_sso_config']&.provider_type,
            )
            redirect '/signin?auth_error=org_join_failed'
          end
        else
          # Canonical domain SSO → create default workspace.
          #
          # require_verification: true (#4735): the IdP asserted this address
          # but nobody proved mailbox control, so a matching pending federated
          # subscription is NOT claimed here — the pending record stays intact
          # until an operator verifies the address (colonel admin or
          # `bin/ots customers verify`), when SetCustomerVerification
          # re-invokes the claim. EnsureDefaultWorkspace also defers for an
          # sso_jit record on every other path (lazy creation, billing), so
          # this flag states the intent rather than carrying it alone.
          Onetime::ErrorHandler.safe_execute(
            'ensure_default_workspace_omniauth',
            external_id: customer.extid,
          ) do
            Auth::Operations::EnsureDefaultWorkspace.new(customer: customer, require_verification: true).call
          # Only the collision is rescued. Onetime::AccountProvisioningUnavailable
          # deliberately is NOT (same reasoning as hooks/account.rb): it
          # persists nothing, and at JIT-create time no other request can hold
          # the creation lock, so it means the datastore failed mid-scan.
          # safe_execute's error log + tracking is the right visibility for
          # that; the SSO login completes and OrganizationContext#auth_org
          # re-runs provisioning on the first authenticated request.
          rescue Auth::Operations::WorkspaceCollision::ProvisioningCollision => ex
            # The account remains persisted and diagnosable. Organization and
            # entitlement access now maps this state to AccountProvisioningFailed
            # instead of retrying the same collision on every request.
            Auth::Logging.log_auth_event(
              :account_provisioning_failed,
              level: :error,
              account_id: account_id,
              external_id: customer.extid,
              provider: omniauth_provider,
              code: customer.provisioning_failure_code,
              classification: ex.collision.classification,
            )
            nil
          end
        end
      ensure
        # The last write of this sign-in to a record it created. One that looks
        # different after a rollback was changed by another request, and stays.
        undo_creation&.remember
      end

      # ========================================================================
      # Failure Configuration
      # ========================================================================
      #
      # Configure flash message and redirect for authentication failures.
      # The default omniauth_on_failure method handles the actual failure flow.
      #
      auth.omniauth_failure_error_flash 'SSO authentication failed. Please try again or use password login.'

      # ========================================================================
      # HOOK: OmniAuth Failure Handler
      # ========================================================================
      #
      # Override to add debug logging before redirecting on failure.
      # The omniauth_error_type and omniauth_error are populated by rodauth-omniauth
      # from OmniAuth's env['omniauth.error.type'] and env['omniauth.error'].
      #
      auth.omniauth_on_failure do
        # Extract error details with safe fallbacks for logging.
        # Use safe navigation and || fallbacks to avoid exceptions.
        error_type  = (omniauth_error_type if respond_to?(:omniauth_error_type)) || :unknown
        # Bounded and flattened: the message is provider-response-derived
        # text an unauthenticated client can shape (see
        # loggable_failure_message).
        error_msg   = Auth::Config::Hooks::OmniAuth.loggable_failure_message(omniauth_error&.message)
        error_class = omniauth_error&.class&.name || 'Unknown'

        # Debug: write to stderr so it shows in overmind/terminal
        warn "[OmniAuth FAILURE] type=#{error_type} class=#{error_class} msg=#{error_msg} " \
             "path=#{Onetime::Application::RequestLogger.redacted_path(request)}"

        # A TENANT flow's failure carries the domain it belongs to (validated
        # or pending id; absent on a platform flow), so the line can be tied
        # to the domain whose owner will ask about it. The method is defined
        # by OmniAuthTenant.configure, so it is guarded like every optional
        # Rodauth method.
        domain_id = tenant_sso_domain_id if respond_to?(:tenant_sso_domain_id)

        Auth::Logging.log_auth_event(
          :omniauth_failure,
          level: :warn,
          **{
            error_type: error_type,
            error_message: error_msg,
            domain_id: domain_id,
            path: request.path,
            ip: Onetime::Utils::ClientIp.from_request(request),
          }.compact,
        )

        # A TENANT flow's failure is recorded against its domain for the
        # owner's settings page; the code is the error TYPE only (bounded and
        # sanitized by the model), never the message. The method is defined
        # by OmniAuthTenant.configure, so it is guarded like every optional
        # Rodauth method.
        record_tenant_sso_failure('provider', error_type) if respond_to?(:record_tenant_sso_failure)

        redirect omniauth_failure_redirect
      end

      auth.omniauth_failure_redirect do
        # Redirect to Vue frontend login page with error indicator.
        # Query param allows frontend to display appropriate error message.
        #
        # A user clicking "Cancel"/"Deny" at the IdP arrives here as OAuth2
        # error=access_denied (OmniAuth surfaces it as the failure type).
        # That's a choice, not a malfunction — route it to its own code so
        # the frontend can render calm "sign-in was cancelled" copy instead
        # of the alarming generic failure message.
        error_type = (omniauth_error_type if respond_to?(:omniauth_error_type)) || :unknown
        if error_type.to_s == 'access_denied'
          '/signin?auth_error=sso_cancelled'
        else
          '/signin?auth_error=sso_failed'
        end
      end
    end
    # rubocop:enable Metrics/PerceivedComplexity

    # Why (if at all) the IdP's email_verified claim withholds the verified
    # stamp from a JIT-provisioned Customer.
    #
    # Two distinct reasons, kept apart because they call for different
    # operator follow-up (see Onetime::Customer::VERIFICATION_HOLDS):
    #
    #   'idp_unverified'   — the IdP EXPLICITLY asserted email_verified: false,
    #                        or, for GitLab, reported no confirmed_at.
    #   'claim_unreadable' — a source raised while the claim was being read.
    #                        FAIL CLOSED: that is not "no claim", it is a claim
    #                        we could not inspect, and an explicit false may be
    #                        hiding behind the error. The old blanket rescue in
    #                        fetch_claim turned this into nil and minted a
    #                        verified Customer. Logged at WARN.
    #
    # Absence is NOT a hold: the claim is an OIDC optional, and several
    # supported providers (Entra ID, plain OAuth2 strategies, GitHub) never
    # emit it at all — treating silence as "unverified" would leave those
    # deployments in exactly the broken state the caller is fixing, while
    # treating it as a positive signal would be us inventing an assertion the
    # IdP never made. So this narrows the verified stamp and can never widen it.
    #
    # GITLAB is the exception. It has no email_verified claim, but GET
    # /api/v4/user (the strategy's raw_info) always carries confirmed_at, null
    # until the account's email is confirmed. For the GitLab strategy that
    # field replaces the claim, and a null or missing confirmed_at holds. The
    # strategy is identified by class, `defined?` because omniauth-gitlab is
    # only required when the GitLab provider registers.
    #
    # Looks in `info` first, then `extra.raw_info` (OIDC UserInfo / the decoded
    # id_token). Both may be a plain Hash or an OmniAuth::AuthHash, and may be
    # string- or symbol-keyed, so every read goes through fetch_claim. Only the
    # reads can raise; ordinary Hash access never does, so a StandardError here
    # is always a misbehaving auth hash.
    #
    # @param info [Hash, OmniAuth::AuthHash, nil] omniauth_info
    # @param extra [Hash, OmniAuth::AuthHash, nil] omniauth_extra
    # @param strategy [OmniAuth::Strategy, nil] omniauth_strategy
    # @return [String, nil] one of Onetime::Customer::VERIFICATION_HOLDS, or
    #   nil when nothing withholds the stamp (claim absent, nil, or truthy)
    def self.email_verification_hold(info:, extra:, strategy: nil)
      if defined?(::OmniAuth::Strategies::GitLab) && strategy.is_a?(::OmniAuth::Strategies::GitLab)
        confirmed_at = fetch_claim(fetch_claim(extra, 'raw_info'), 'confirmed_at')
        return confirmed_at.to_s.strip.empty? ? 'idp_unverified' : nil
      end

      raw_info = fetch_claim(extra, 'raw_info')

      claim = fetch_claim(info, 'email_verified')
      claim = fetch_claim(raw_info, 'email_verified') if claim.nil?
      return 'idp_unverified' if explicit_false?(claim)

      # Entra ID's optional `xms_edov` claim (#4735, RISK-2026-10-10-02 R2b):
      # "Boolean value indicating whether the user's email domain owner has
      # been verified." An explicit false means Microsoft has NOT verified
      # that the tenant owns the email's domain, so the address is not even
      # domain-anchored and the stamp is withheld. true is domain-OWNER
      # verification, not mailbox control: it never upgrades the stamp beyond
      # 'sso' and is not mailbox proof (Customer::MAILBOX_VERIFIED_BY).
      # Absence is not a hold (the claim is opt-in per app registration; see
      # docs/authentication/per-install-sso.md). Read AFTER email_verified so
      # an IdP asserting both reports the stronger, user-level reason.
      return 'domain_unverified' if explicit_false?(fetch_claim(raw_info, 'xms_edov'))

      nil
    rescue StandardError => ex
      Auth::Logging.log_auth_event(
        :omniauth_email_verified_claim_unreadable,
        level: :warn,
        error_class: ex.class.name,
        error_message: ex.message,
        info_class: info.class.name,
        extra_class: extra.class.name,
      )
      'claim_unreadable'
    end

    # The reason recorded with an account whose address the provider left
    # unverified at the sign-in that created it (review finding G26-C5).
    #
    # It is on the customer record (Customer#verification_hold), and on the
    # accounts row once the row was written from that record
    # (Auth::AccountEmailVerification). Either one counts: a customer record
    # that was lost and made again has none, and a database without migration
    # 015 has no column for it. On the customer record it stays when an operator
    # verifies the account and when the address changes.
    #
    # @param account [Hash] the accounts row
    # @param customer [Onetime::Customer, nil] its customer record
    # @return [String, nil]
    def self.recorded_verification_hold(account, customer = Auth::Config::Hooks::Account.resolve_customer(account))
      Auth::UnprovenAddress.recorded_hold(account, customer)
    end

    # The recorded reason, when nobody has proven the address since. A proof is
    # in accounts.email_verified_at, or on a customer record with the same
    # address (Customer#mailbox_verified?: a link that was mailed there, or an
    # operator). The reason stays on the customer record after that, so it alone
    # says nothing.
    #
    # nil for an unverified row, which omniauth_verify_account? in
    # features/omniauth.rb decides on: it refuses any recorded reason.
    #
    # @param account [Hash] the accounts row, empty when there is none
    # @param customer [Onetime::Customer, nil] its customer record
    # @return [String, nil]
    def self.unproven_address_hold(account, customer = Auth::Config::Hooks::Account.resolve_customer(account))
      Auth::UnprovenAddress.hold(account, customer)
    end

    # Why a pending invitation for the customer's address is not theirs to use
    # at an SSO sign-in, or nil when it is.
    #
    # An invitation is for whoever reads the mailbox it was sent to. A provider
    # that says it did not verify the address, at this sign-in or at the one
    # that created the account, leaves open who that is, until the address is
    # proven (a link that was mailed there, or an operator). A provider that
    # does not say either way is not a hold, as in email_verification_hold.
    #
    # Unlike unproven_address_hold this also counts what the provider says now,
    # also when it sends another address than the account has, and does not
    # depend on the status of the accounts row. The invitation is
    # found by the customer's address, so a proof on the row counts only when
    # the row has the same one.
    #
    # @param account [Hash] the accounts row
    # @param customer [Onetime::Customer] its customer record
    # @param current_hold [String, nil] email_verification_hold of this sign-in
    # @return [String, nil]
    def self.invited_address_hold(account, customer, current_hold: nil)
      hold = current_hold || recorded_verification_hold(account, customer)
      return if hold.nil? || customer.mailbox_verified?
      return if account[:email_verified_at] && OT::Utils.same_mailbox?(customer.email, account[:email].to_s)

      hold
    end

    # Is a boolean-ish IdP claim an EXPLICIT false?
    #
    # nil (claim absent) is never false. Some providers stringify the claim
    # ("false"); false and "false" are the same assertion. Anything else (true,
    # "true", 1, garbage) is not.
    #
    # SAML (#4450): RequestBoundSAML hands raw_info over as a plain Hash of
    # attribute name => Array<String>, so an IdP attribute named
    # `email_verified` arrives as ["false"] — whose #to_s is '["false"]', not
    # 'false'. Without the unwrap an explicit IdP veto would be silently
    # ignored on exactly one protocol. ANY false among the values counts: the
    # callers only ever narrow the verified stamp. (SAML defines no such
    # claim; with the attribute absent, a SAML JIT account is verified on IdP
    # trust alone — never held as 'claim_unreadable', since a plain Hash read
    # cannot raise.)
    #
    # @param claim [Object, Array, nil] the raw claim value
    # @return [Boolean]
    def self.explicit_false?(claim)
      return false if claim.nil?

      values = claim.is_a?(Array) ? claim : [claim]
      values.any? { |value| value.to_s.strip.downcase == 'false' }
    end

    # Key-shape-tolerant single-key read. Returns nil for a missing key or an
    # unindexable source. Deliberately does NOT rescue: a source whose `[]`
    # raises must surface to email_verification_hold, which fails closed.
    #
    # @param source [#[], nil]
    # @param key [String] string key; the symbol form is tried as a fallback
    # @return [Object, nil]
    def self.fetch_claim(source, key)
      return nil unless source.respond_to?(:[])

      value = source[key]
      value = source[key.to_sym] if value.nil?
      value
    end

    # Does the located account have a password the Phase 3 interstitial can
    # challenge? True when a Rodauth password hash exists, OR (coverage) when a
    # password still resident in Redis under the simple->full migration
    # (config/overrides/password_migration.rb) has not yet been written to
    # account_password_hashes. Consulting the migration source keeps those
    # (shrinking, self-healing) accounts on the interstitial instead of the H-3
    # dead-end, and does NOT weaken anything: the bind is still gated on the POST
    # /auth/link-sso password verify, which itself routes through password_match?
    # -> migrate_password_from_redis (the SAME transparent path a normal login
    # uses), and the account was already LOCATED by the caller, so no new
    # existence / has-password oracle is introduced. SQL-first short-circuit
    # avoids the Redis read for the migrated common case. Extracted from
    # account_from_omniauth to keep that hook's branching (and complexity)
    # contained.
    #
    # FAIL DIRECTION on probe error is the CALLER'S call (error_result):
    # - The omniauth interstitial minting (default false) fails SAFE by falling
    #   through to the H-3 refusal — never a weaker bind.
    # - The password-modification gate (config/overrides/password_migration.rb)
    #   passes true: on a probe outage an account must be TREATED as
    #   password-holding, so modifications stay password-gated (fail closed)
    #   rather than silently exempting a possibly-hijacked session.
    #
    # SHARED with the modifications_require_password? gate in that file: a
    # Redis-resident (not-yet-migrated) password must satisfy that gate the
    # same way it satisfies this interstitial — has_password? alone cannot see
    # it (it reads only account_password_hashes).
    #
    # @param hash_ds [Sequel::Dataset] account_password_hashes scoped to the id
    # @param normalized_email [String] email that located the account
    # @param provider [String] provider/context tag (logging only)
    # @param error_result [Boolean] value returned when the probe errors
    # @return [Boolean]
    def self.account_has_challengeable_password?(hash_ds, normalized_email, provider, error_result: false)
      return true if hash_ds.any?

      Onetime::Customer.email_exists?(normalized_email) &&
        !!Onetime::Customer.find_by_email(normalized_email)&.has_passphrase?
    rescue StandardError => ex
      Auth::Logging.log_auth_event(
        :omniauth_link_password_probe_error,
        level: :warn,
        email: OT::Utils.obscure_email(normalized_email),
        provider: provider,
        error: ex.message,
      )
      error_result
    end

    # Send the Phase 4 mailbox-proof link and report whether it was ACTUALLY
    # dispatched.
    #
    # The obvious call — Publisher.enqueue_email(..., fallback: :sync) — CANNOT
    # answer that question, and this is the one send in the app where a wrong
    # answer strands the user: the callback redirects them to "check your inbox"
    # while the only credential that completes the link never arrives, and the
    # token lives out its TTL orphaned. Publisher returns true when QUEUED and
    # false when the fallback ran, and execute_fallback DISCARDS
    # send_synchronously's boolean (lib/onetime/jobs/publisher.rb:551-553), which
    # itself swallows Onetime::Mail::DeliveryError by contract (publisher.rb:595-600,
    # 621-623) — so a REJECTED send is indistinguishable from a queued one. Three
    # further paths are silent successes at the MAIL layer, on the QUEUED route
    # too: a suppressed recipient, EMAILER_MODE=disabled (Delivery::Disabled) and,
    # in demo mode, a recipient outside MAIL_ALLOWED_DOMAINS. Onetime::Mail.deliver
    # returns nil for all three. The Logger backend returns
    # a Delivery::NotTransmitted, which is not nil: a log-only install still
    # hands the link to whoever reads the log.
    #
    # So this auth-critical call site does the send itself:
    #   1. probe the three silent-drop conditions BEFORE claiming anything;
    #   2. hand the message to RabbitMQ with fallback: :none, so a true return
    #      means genuinely QUEUED and never "fell back to something I cannot
    #      see" — the queued happy path stays non-blocking for the callback;
    #   3. when nothing was queued (jobs disabled, RabbitMQ down), deliver INLINE
    #      through the same mail path the worker uses, where a nil return (nothing
    #      dispatched) and a raised DeliveryError are both visible to us.
    #
    # NOT fallback: :raise — that refuses to deliver at all when RabbitMQ is down,
    # turning a degraded-but-working install into a broken one. Publisher's own
    # semantics are deliberately left ALONE: every other mailer in the app shares
    # them and none of them are auth-critical in this way.
    #
    # @param data [Hash] :sso_link_verification template data (email_address,
    #   confirm_url, provider, locale, ...)
    # @return [Boolean] true only when queued or observably dispatched
    # @raise [StandardError] transport/delivery errors from the inline path; the
    #   caller audits them and fails closed
    def self.deliver_sso_link_verification(data)
      require 'onetime/mail'

      return false unless sso_link_mail_deliverable?(data[:email_address].to_s)

      # Queued delivery is the happy path: non-blocking for the callback, and the
      # worker owns retry/DLQ from there.
      return true if Onetime::Jobs::Publisher.enqueue_email(:sso_link_verification, data, fallback: :none)

      # Nothing queued → deliver here and READ the outcome. nil means the mail
      # layer dispatched nothing; a transport failure raises DeliveryError, which
      # the caller treats as not-sent. Locale is passed the way EmailWorker passes
      # it (EmailWorker#deliver_templated_email) — Publisher's in-process fallback
      # drops it and always renders 'en'.
      locale = data[:locale].to_s.strip
      locale = OT.default_locale if locale.empty?

      !Onetime::Mail.deliver(:sso_link_verification, data, locale: locale).nil?
    end

    # Whether a message to this address would be dispatched at all: the ways a
    # send is dropped without a word, checked before one is made.
    #
    # @param recipient [String]
    # @return [Boolean]
    def self.sso_link_mail_deliverable?(recipient)
      require 'onetime/mail'

      # Silent-drop probe 1: the install has no delivery at all (EMAILER_MODE=
      # disabled/none). Config-only query, no backend instantiated.
      return false if %w[disabled none].include?(Onetime::Mail::Mailer.determine_provider.to_s)

      # Silent-drop probe 2: the recipient is suppressed, so every send to it is
      # skipped — including the queued one, which could never report back here.
      # FAIL-OPEN on a probe error, matching the mail layer's own guard contract
      # (Delivery::Base#suppressed_recipient?): a suppression-check failure must
      # never block a send. The real send re-runs the same guard.
      suppressed = begin
        defined?(Onetime::EmailSuppression) && Onetime::EmailSuppression.suppressed?(recipient)
      rescue StandardError => ex
        OT.le "[sso-link] suppression probe failed (failing open): #{ex.message}"
        false
      end
      return false if suppressed

      # Silent-drop probe 3: the demo mail policy blocks the recipient, and the
      # worker records a blocked message as skipped. Always true outside demo mode.
      Onetime.demo_mode.permits_mail_to?(recipient)
    end
  end
end
