# lib/onetime/operations/admin_verify_domain.rb
#
# frozen_string_literal: true

# Reuses (does not rewrite) the incumbent domain-verify operation. Loaded at the
# call site (the colonel logic class), so require the dependencies explicitly —
# the same convention the CLI + domain API logic follow.
require 'onetime/operations/verify_domain'
require 'onetime/models/colonel_audit_event'

module Onetime
  module Operations
    # ADMIN domain-verify wrapper: run DNS/SSL verification for a single custom
    # domain as a colonel / operator action, and record it in the admin audit
    # trail (epic #31 / CONTRACT 4).
    #
    # This deliberately does NOT re-implement verification — it delegates to the
    # incumbent {Onetime::Operations::VerifyDomain} (the shared DNS/SSL verifier
    # with atomic persistence semantics, issue #3080) and adds exactly one
    # {Onetime::ColonelAuditEvent} per call.
    #
    # ## Why a wrapper instead of auditing inside VerifyDomain
    #
    # The bare `VerifyDomain` op is also driven by NON-admin callers — the
    # `bin/ots domains verify` CLI, the `DomainsAPI::Logic::Domains::VerifyDomain`
    # customer endpoint, and the scheduled `domain_refresh_job`. None of those are
    # admin actions and must not land in the admin audit trail; auditing inside the
    # bare op would mislabel every scheduled/self-service verification as operator
    # activity AND perturb the CLI's golden-master output. So the audit lives in
    # this admin-only wrapper (mirrors the customer-verify precedent
    # {Auth::Operations::Customers::SetVerification}); the incumbent op is untouched.
    #
    # A verify always potentially mutates state (it persists the refreshed
    # verified/resolving flags + `updated`), so — unlike the customer wrapper, which
    # only audits an actual change — this records EXACTLY ONE event per call
    # regardless of the DNS outcome, with `result:` reflecting success/failure. That
    # is the mutating-op audit contract (CONTRACT 4): one event per mutating action.
    #
    # The underlying {Onetime::Operations::VerifyDomain::Result} is returned
    # unchanged so the caller can surface the honest verification outcome
    # (verified / resolving / pending / unverified, or an error) to the operator.
    class AdminVerifyDomain
      # Audit verb recorded for every admin domain verification.
      AUDIT_VERB = 'domain.verify'

      # @param domain [Onetime::CustomDomain] target domain (caller ensures non-nil)
      # @param actor [String, #extid, #email] acting admin's PUBLIC identity
      #   (colonel extid/email). Never an internal objid.
      # @param persist [Boolean] whether to save verification changes (default true;
      #   pass false for a read-only health check — still audited as an attempt).
      # @param skip_tls_probe_on_failure [Boolean] passed to VerifyDomain
      #   (default false)
      # @param tls_probe_cooldown [Integer, nil] seconds, passed to
      #   VerifyDomain (default nil)
      def initialize(domain:, actor:, persist: true, skip_tls_probe_on_failure: false, tls_probe_cooldown: nil)
        @domain                    = domain
        @actor                     = actor
        @persist                   = persist
        @skip_tls_probe_on_failure = skip_tls_probe_on_failure
        @tls_probe_cooldown        = tls_probe_cooldown
      end

      # @return [Onetime::Operations::VerifyDomain::Result] the verification result
      #   (passthrough from the incumbent op).
      def call
        result = Onetime::Operations::VerifyDomain.new(
          domain: @domain,
          persist: @persist,
          skip_tls_probe_on_failure: @skip_tls_probe_on_failure,
          tls_probe_cooldown: @tls_probe_cooldown,
        ).call

        Onetime::ColonelAuditEvent.record(
          actor: @actor,
          verb: AUDIT_VERB,
          target: @domain.extid,
          result: result.success? ? :success : :failure,
          detail: {
            previous_state: result.previous_state.to_s,
            current_state: result.current_state.to_s,
            dns_validated: result.dns_validated,
            dns_indeterminate: result.dns_indeterminate,
            # Names why `verified` moved when dns_indeterminate is also true
            # (:confirmation_expired withdraws it; plain :indeterminate does not).
            dns_outcome: result.dns_outcome.to_s,
            confirmation_expired: result.confirmation_expired,
            dns_message: result.dns_message,
            override_held: result.override_held,
            is_resolving: result.is_resolving,
            ssl_ready: result.ssl_ready,
            # true: no handshake was made, so ssl_ready (false) is the
            # recorded issuance failure and not an observed result.
            tls_probe_skipped: result.tls_probe_skipped,
            # true: another change had the name lock, so the virtual host
            # was neither read nor stored; is_resolving and ssl_ready are
            # nil, and persisted is about the TXT result alone.
            vhost_check_skipped: result.vhost_check_skipped,
            persisted: result.persisted,
          },
        )

        result
      end
    end
  end
end
