# lib/onetime/session/customer_session_evaluator.rb
#
# frozen_string_literal: true

require_relative '../session'
require_relative 'active_session_gate'
require_relative 'impersonation'
require_relative 'surface'

module Onetime
  # Resolves customer identity for routes, helpers, and bootstrap.
  #
  # Keep the checks in policy order: session, MFA, authenticated flag,
  # external identity (with the Rodauth account in full mode), surface, customer load, suspension, credential watermark,
  # caller-owned admin boundary (`before_active`), active-session gate, then
  # impersonation. Route authorization and organization context follow.
  #
  # A legacy Rack session without a join key can yield `:skipped` from the
  # active-session gate. That is an exemption, not verified membership.
  class Session::CustomerSessionEvaluator
    ENV_KEY = 'onetime.customer_session_verdict'

    STATUSES = [:authenticated, :anonymous, :mfa_pending, :rejected, :unavailable].freeze

    REASONS = [
      :authenticated,
      :session_missing,
      :awaiting_mfa,
      :not_authenticated,
      :identity_missing,
      :surface_mismatch,
      :customer_not_found,
      :account_suspended,
      :stale_credentials,
      :admin_session_expired,
      :active_session_revoked,
      :active_session_unavailable,
      :customer_unavailable,
    ].freeze

    class Verdict
      attr_reader :status, :reason, :principal, :customer, :impersonation, :detail

      def initialize(status:, reason:, principal: nil, customer: nil, impersonation: nil, detail: nil)
        raise ArgumentError, "unknown customer-session status: #{status}" unless STATUSES.include?(status)
        raise ArgumentError, "unknown customer-session reason: #{reason}" unless REASONS.include?(reason)
        if status != :authenticated && (principal || customer || impersonation)
          raise ArgumentError, 'identity is available only for an authenticated verdict'
        end
        if status == :authenticated && (principal.nil? || customer.nil?)
          raise ArgumentError, 'an authenticated verdict requires a principal and a customer'
        end

        @status        = status
        @reason        = reason
        @principal     = principal
        @customer      = customer
        @impersonation = impersonation
        @detail        = detail
        freeze
      end

      def authenticated?
        status == :authenticated
      end

      def anonymous?
        status == :anonymous
      end

      def mfa_pending?
        status == :mfa_pending
      end

      def rejected?
        status == :rejected
      end

      def unavailable?
        status == :unavailable
      end
    end

    class << self
      # While accounts are off (AUTH_ENABLED=false) no session identifies
      # anybody, on any surface and whatever its state. A session from before
      # the setting changed is disregarded and not ended, so it works again,
      # within its normal lifetime, once accounts are back on.
      def evaluate(session, env:, before_active: nil)
        return disregard(env) unless accounts_enabled?

        new(session, env: env, before_active: before_active).evaluate
      end

      def forget(env)
        env.delete(ENV_KEY) if env.is_a?(Hash)
      end

      # Settle this request as anonymous without reading its session, for a
      # surface where accounts are off (#4971). The verdict replaces the memo,
      # so later readers of the same request agree. The session is not changed.
      #
      # @param env [Hash, nil] the Rack env
      # @return [Verdict]
      def disregard(env)
        verdict      = Verdict.new(status: :anonymous, reason: :not_authenticated)
        env[ENV_KEY] = verdict if env.is_a?(Hash)
        verdict
      end

      private

      # Strict, like the other readers of the master switch
      # (CustomDomain::SigninConfig.global_auth_enabled): anything but true,
      # a missing setting included, is off.
      def accounts_enabled?
        OT.conf&.get('site.authentication.enabled', nil) == true
      end
    end

    def initialize(session, env:, before_active: nil)
      @session       = session
      @env           = env
      @before_active = before_active
    end

    def evaluate
      return from_memo if @env.is_a?(Hash) && @env.key?(ENV_KEY)

      verdict       = evaluate_uncached
      @env[ENV_KEY] = verdict if @env.is_a?(Hash)
      verdict
    end

    private

    def from_memo
      with_caller_boundary(@env[ENV_KEY])
    end

    # The memo is keyed by request, not by caller. A verdict cached by a caller
    # without +before_active+ (a public route, a view, a compatibility helper)
    # has not been through this caller's boundary, so an authenticated memo is
    # re-judged against it before it is returned. A refusal replaces the memo:
    # the request is refused for every later reader too.
    def with_caller_boundary(cached)
      return cached unless @before_active && cached.authenticated?

      boundary_verdict = @before_active.call(cached.principal)
      return cached unless boundary_verdict

      @env[ENV_KEY] = boundary_verdict
    end

    def evaluate_uncached
      return verdict(:anonymous, :session_missing) unless @session
      return verdict(:mfa_pending, :awaiting_mfa) if @session['awaiting_mfa'] == true
      return verdict(:anonymous, :not_authenticated) unless @session['authenticated'] == true

      external_id = @session['external_id']
      return verdict(:rejected, :identity_missing) if external_id.to_s.empty?
      return verdict(:rejected, :identity_missing) if rodauth_account_missing?
      # No Rack env (a bare helper harness) means no resolved surface to match:
      # refuse, as the compatibility helper did before the evaluator.
      return verdict(:rejected, :surface_mismatch) unless @env.is_a?(Hash)

      case Session::Surface.match_status(@session, @env)
      when :mismatch
        return verdict(:rejected, :surface_mismatch)
      when :unavailable
        # The request's surface could not be read, which says nothing about
        # whether the session belongs here. The customer store is the same
        # datastore, so this is its outage verdict: refuse, keep the session.
        return verdict(:unavailable, :customer_unavailable)
      end

      principal = resolve_customer(external_id)
      return principal if principal.is_a?(Verdict)
      return verdict(:rejected, :customer_not_found) unless principal

      unavailable = verify_customer(principal)
      return unavailable if unavailable.is_a?(Verdict)
      return verdict(:rejected, :account_suspended) if unavailable == :suspended
      return verdict(:rejected, :stale_credentials) if unavailable == :stale_credentials

      boundary_verdict = @before_active&.call(principal)
      return boundary_verdict if boundary_verdict

      case Session::ActiveSessionGate.verdict(@session, env: @env)
      when :revoked
        return verdict(:rejected, :active_session_revoked)
      when :unavailable
        return verdict(:unavailable, :active_session_unavailable)
      end

      customer, marker = Session::Impersonation.resolve(@session, principal, env: @env)
      verdict(
        :authenticated,
        :authenticated,
        principal: principal,
        customer: customer,
        impersonation: marker,
      )
    end

    # In full mode every sign-in goes through Rodauth, whose login stamps
    # account_id into the session (SyncSession). An authenticated session
    # without it was written by the simple-mode login: before the install
    # switched to full mode, or through the simple-mode routes while they
    # still answered in full mode. Neither passed Rodauth's second factor or
    # created an active-session row, so the session is refused rather than
    # exempted from the active-session gate.
    def rodauth_account_missing?
      return false unless Onetime.auth_config&.full_enabled?

      @session['account_id'].to_s.empty?
    end

    # Session identity is resolved by extid ONLY. Email fallback is deliberately
    # excluded: session +external_id+ is meant to carry an extid (+ur_...+), and
    # if it ever holds an email (data corruption, bug, or a hostile write) an
    # email fallback would resolve whichever account owns that email — a
    # cross-identity resolution the anonymous compatibility path never allowed.
    # Operator-supplied identifiers (e.g. impersonation redemption) use a
    # different, broader loader under a different threat model.
    #
    # The rescue boundary matches the former anonymous compatibility loader's:
    # customer storage failures and the predicates that immediately verify the
    # loaded record return the typed unavailable verdict, so public routes
    # remain reachable while protected routes see the refusal. The surface
    # check reaches the same verdict when it cannot read the request's
    # surface (Onetime::Session::Surface.match_status). Caller-owned,
    # active-session, and impersonation errors remain outside this boundary
    # and retain their existing handling.
    def resolve_customer(external_id)
      Customer.find_by_extid(external_id)
    rescue StandardError => ex
      customer_unavailable(ex)
    end

    def verify_customer(principal)
      return :suspended if principal.suspended?
      return :stale_credentials if predates_credential_change?(principal)

      nil
    rescue StandardError => ex
      customer_unavailable(ex)
    end

    def customer_unavailable(ex)
      OT.le "[auth_strategy] Failed to load customer: #{ex.message}"
      OT.ld ex.backtrace.first(3).join("\n")
      verdict(:unavailable, :customer_unavailable)
    end

    def predates_credential_change?(principal)
      watermark = principal.last_password_update.to_i
      return false unless watermark.positive?

      @session['authenticated_at'].to_i <= watermark
    end

    def verdict(status, reason, **)
      Verdict.new(status: status, reason: reason, **)
    end
  end
end
