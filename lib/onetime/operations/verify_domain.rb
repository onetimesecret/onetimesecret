# lib/onetime/operations/verify_domain.rb
#
# frozen_string_literal: true

require_relative 'verify_domain/confirmation_window'
require_relative 'sender_identity_lease'
require_relative 'domains/inspect_vhost'

module Onetime
  module Operations
    #
    # Verifies domain ownership and SSL status for custom domains.
    # Extracted from API logic for reuse in CLI tools and testing.
    #
    # Single domain usage:
    #   result = VerifyDomain.new(domain: custom_domain).call
    #   result.dns_validated  # => true/false
    #   result.ssl_ready      # => true/false/nil
    #
    # Bulk domain usage:
    #   result = VerifyDomain.new(domains: domain_list).call
    #   result.verified_count # => 5
    #   result.results        # => [Result, Result, ...]
    #
    # Options:
    #   - persist: Whether to save changes to Redis and provision virtual hosts
    #     (default: true); false performs a read-only health check
    #   - rate_limit: Delay in seconds between domains in bulk mode
    #     (default: nil, the strategy's own bulk_rate_limit)
    #   - strategy: Custom validation strategy (default: the one in effect for
    #     each domain, its own override or the install's)
    #   - skip_tls_probe_on_failure: With Caddy on-demand TLS, leave out the
    #     TLS handshake for a domain whose certificate issuance has a current
    #     failure and only look the name up (default: false). See
    #     #tls_probe_skipped_result.
    #   - tls_probe_cooldown: The same, but only until the last recorded
    #     failure is this many seconds old (default: nil, no cooldown). The
    #     verify endpoints pass TLS_PROBE_COOLDOWN.
    #
    # Existing verification flow spans ownership, provider, and persistence.
    # rubocop:disable-next Metrics/ClassLength
    class VerifyDomain
      include Onetime::LoggerMethods

      # Immutable result for single domain verification
      Result = Data.define(
        :domain,          # CustomDomain instance
        :previous_state,  # Symbol: :unverified, :pending, :resolving, :verified
        :current_state,   # Symbol: :unverified, :pending, :resolving, :verified
        :dns_validated,   # Boolean: TXT record matches
        # Boolean: the TXT check produced no answer; verified left unchanged
        # unless confirmation_expired is also true (see ConfirmationWindow)
        :dns_indeterminate,
        :dns_message,     # String or nil: strategy's description of the TXT outcome
        :override_held,   # Boolean: TXT check failed but an operator override kept verified
        :confirmation_expired, # Boolean: indeterminate for longer than the confirmation window; verified withdrawn
        :ssl_ready,       # Boolean or nil: has valid SSL certificate; nil means unknown
        :is_resolving,    # Boolean or nil: DNS resolving to correct target; nil means unknown
        :persisted,       # Boolean: changes were saved
        :error,           # String or nil: error message if failed
        # Boolean: not checked, because the record has no organization
        # (see VerifyDomain#verify_single); nothing was written
        :skipped,
        # Boolean: the TLS probe was left out because certificate issuance
        # has a current failure (skip_tls_probe_on_failure,
        # tls_probe_cooldown); ssl_ready is false, and is_resolving comes
        # from a lookup that opened no connection
        :tls_probe_skipped,
        # Integer or nil: epoch seconds from which a check with
        # tls_probe_cooldown runs the skipped probe again
        :tls_probe_retry_at,
        # Boolean: another change had the name lock, so the virtual host was
        # neither read nor stored; persisted is then about the TXT result
        # alone (see VerifyDomain#status_and_persistence_under_name_lease)
        :vhost_check_skipped,
      ) do
        def initialize(dns_indeterminate: false, dns_message: nil, override_held: false,
                       confirmation_expired: false, skipped: false, tls_probe_skipped: false,
                       tls_probe_retry_at: nil, vhost_check_skipped: false, **)
          super
        end

        def success?
          error.nil?
        end

        # One label for the TXT outcome, for operator-facing output.
        # @return [Symbol] :skipped, :validated, :confirmation_expired,
        #   :indeterminate, :override_held, :failed
        def dns_outcome
          return :skipped if skipped
          return :validated if dns_validated
          # Still an indeterminate check (dns_indeterminate stays true), but
          # unlike plain :indeterminate it did not leave verified unchanged.
          return :confirmation_expired if confirmation_expired
          return :indeterminate if dns_indeterminate

          override_held ? :override_held : :failed
        end

        # The domain lost :verified on this run (the signature of the SSO
        # breakage incidents: verified gates every auth URL).
        def demoted?
          previous_state == :verified && current_state != :verified
        end

        def changed?
          previous_state != current_state
        end

        def to_h
          {
            domain: domain&.display_domain,
            previous_state: previous_state,
            current_state: current_state,
            dns_validated: dns_validated,
            dns_indeterminate: dns_indeterminate,
            dns_message: dns_message,
            dns_outcome: dns_outcome,
            override_held: override_held,
            confirmation_expired: confirmation_expired,
            ssl_ready: ssl_ready,
            is_resolving: is_resolving,
            persisted: persisted,
            error: error,
            skipped: skipped,
            tls_probe_skipped: tls_probe_skipped,
            tls_probe_retry_at: tls_probe_retry_at,
            vhost_check_skipped: vhost_check_skipped,
          }
        end
      end

      # Immutable result for bulk domain verification
      BulkResult = Data.define(
        :total,           # Integer: total domains processed
        :verified_count,  # Integer: domains with dns_validated=true
        :failed_count,    # Integer: domains with errors
        :skipped_count,   # Integer: domains skipped (no organization, see Result#skipped)
        :indeterminate_count, # Integer: domains whose TXT check produced no answer
        :demoted_count,   # Integer: domains that lost :verified on this run
        :confirmation_expired_count, # Integer: of those, indeterminate past the confirmation window
        :results,         # Array<Result>: individual results
        :duration_seconds, # Float: total processing time
      ) do
        def initialize(indeterminate_count: 0, demoted_count: 0, confirmation_expired_count: 0, **)
          super
        end

        def success?
          failed_count == 0
        end

        def to_h
          {
            total: total,
            verified_count: verified_count,
            failed_count: failed_count,
            skipped_count: skipped_count,
            indeterminate_count: indeterminate_count,
            demoted_count: demoted_count,
            confirmation_expired_count: confirmation_expired_count,
            duration_seconds: duration_seconds,
            results: results.map(&:to_h),
          }
        end
      end

      # The ownership fields besides ownership_verified that a TXT result can
      # change (see apply_ownership_result and ConfirmationWindow).
      OWNERSHIP_STATE_FIELDS = [:verified_by_override, :verified_confirmed_at, :verified_unconfirmed_since].freeze

      # Seconds a verify endpoint leaves the TLS probe out after a failed
      # first certificate issuance. The probe's handshake makes Caddy start
      # another ACME order, and a click repeats it at once.
      #
      # Let's Encrypt allows up to 5 authorization failures per identifier
      # per account every hour and gives one back every 12 minutes. Past the
      # limit it refuses new orders for the identifier
      # (https://letsencrypt.org/docs/rate-limits/, "Authorization Failures
      # per Identifier per Account"). This is that 12 minute interval. It
      # spaces out the orders the endpoints start; it does not by itself keep
      # a domain under the limit, since the scheduled refresh and visitors
      # start orders too, and one order can fail more than one authorization.
      TLS_PROBE_COOLDOWN = 12 * 60

      # @param domain [Onetime::CustomDomain, nil] Single domain to verify
      # @param domains [Array<Onetime::CustomDomain>, nil] Multiple domains for bulk mode
      # @param strategy [Onetime::DomainValidation::BaseStrategy, nil] Validation strategy
      # @param persist [Boolean] Whether to save changes to Redis
      # @param rate_limit [Numeric, nil] Delay in seconds between domains (bulk
      #   mode). nil defers to the strategy's bulk_rate_limit; any number,
      #   including 0, overrides it.
      # @param skip_tls_probe_on_failure [Boolean] see the Options above
      # @param tls_probe_cooldown [Integer, nil] seconds; see the Options above
      def initialize(domain: nil, domains: nil, strategy: nil, persist: true, rate_limit: nil,
                     skip_tls_probe_on_failure: false, tls_probe_cooldown: nil)
        @domain                    = domain
        @domains                   = domains
        @strategy                  = strategy
        @persist                   = persist
        @rate_limit                = rate_limit
        @skip_tls_probe_on_failure = skip_tls_probe_on_failure
        @tls_probe_cooldown        = tls_probe_cooldown

        validate_arguments!
      end

      # Executes domain verification
      #
      # @return [Result, BulkResult] Single or bulk result depending on mode
      def call
        if bulk_mode?
          verify_bulk
        else
          verify_single(@domain)
        end
      end

      private

      def validate_arguments!
        if @domain.nil? && (@domains.nil? || @domains.empty?)
          raise ArgumentError, 'Must provide either domain: or domains:'
        end

        if @domain && @domains&.any?
          raise ArgumentError, 'Cannot provide both domain: and domains:'
        end
      end

      def bulk_mode?
        @domains&.any?
      end

      # The strategy for the domain being verified: the injected one, else the
      # one in effect for that domain (its own override or the install's,
      # ADR-015). One page of a bulk run can therefore mix strategies.
      def strategy
        strategy_for(@current_domain)
      end

      # One instance per distinct strategy for the life of the operation.
      #
      # @param domain [Onetime::CustomDomain, nil]
      # @return [Onetime::DomainValidation::BaseStrategy]
      def strategy_for(domain)
        return @strategy if @strategy

        key                 = Onetime::DomainValidation::Features.override_strategy_name(domain) || :install
        @strategies       ||= {}
        @strategies[key]  ||= Onetime::DomainValidation::Strategy.for_config(domain)
      end

      # A bulk run loads its records up front and can take minutes to reach
      # one. `bin/ots domains strategy` may have changed that domain's
      # strategy in the meantime, and the full save below would write the
      # old value back. Re-read it before choosing the strategy and again
      # before each save (CustomDomain#reload_validation_strategy!).
      def current_strategy!(domain)
        domain.reload_validation_strategy! if domain.is_a?(Onetime::CustomDomain)
      end

      # Verify a single domain
      #
      # A record with no organization is skipped (skipped_result): it is
      # never served (CustomDomain#served_as_tenant?), so its ownership has
      # nothing to decide. It also keeps a copy loaded before an operator
      # adopted the record (CustomDomain.claim_orphaned_domain) from writing
      # its result over the verification the adoption reset.
      #
      # @param domain [Onetime::CustomDomain] Domain to verify
      # @return [Result] Verification result
      def verify_single(domain)
        @current_domain = domain
        return skipped_result(domain) if domain.org_id.to_s.empty?

        current_strategy!(domain)

        previous_state = domain.verification_state

        # Perform DNS ownership validation
        dns_result = validate_ownership(domain)
        window     = ConfirmationWindow.new(domain, dns_result)

        # Check SSL/resolution status. A missing virtual host is created only
        # in a persistent run once ownership is verified (see #check_status).
        provision                = @persist && ownership_verified_after?(domain, dns_result, window)
        status_result, persisted = if @persist
                                     status_and_persistence_under_name_lease(domain, dns_result, window, provision: provision)
                                   else
                                     [check_status(domain, provision: false), false]
                                   end

        current_state            = domain.verification_state

        # Auto-fetch the domain's favicon on the transition INTO :verified. Fires
        # only when the domain first reaches :verified — not on every re-verify of
        # an already-verified domain — so periodic domain_refresh runs don't re-queue.
        # This path covers both the API verify and the scheduled domain_refresh_job,
        # since both route through verify_single. (#3780)
        if current_state == :verified && previous_state != :verified
          enqueue_favicon_fetch(domain)
        end

        result = Result.new(
          domain: domain,
          previous_state: previous_state,
          current_state: current_state,
          dns_validated: dns_result[:validated] || false,
          dns_indeterminate: dns_result[:indeterminate] == true,
          dns_message: dns_result[:message],
          override_held: override_held?(domain, dns_result),
          confirmation_expired: window.expired?,
          ssl_ready: status_result[:has_ssl],
          is_resolving: status_result[:is_resolving],
          persisted: persisted,
          error: nil,
          tls_probe_skipped: status_result[:tls_probe_skipped] == true,
          tls_probe_retry_at: status_result[:tls_probe_retry_at],
          vhost_check_skipped: status_result[:name_lock_busy] == true,
        )

        log_notable_outcome(result, dns_result, window)
        result
      rescue StandardError => ex
        logger.error 'Domain verification failed',
          domain: domain&.display_domain,
          error: ex.message,
          error_class: ex.class.name

        Result.new(
          domain: domain,
          previous_state: domain&.verification_state,
          current_state: domain&.verification_state,
          dns_validated: false,
          dns_indeterminate: true, # nothing was learned about the TXT record
          ssl_ready: nil,
          is_resolving: nil,
          persisted: false,
          error: ex.message,
        )
      end

      # The result for a record with no organization: nothing checked,
      # nothing written.
      #
      # @param domain [Onetime::CustomDomain]
      # @return [Result]
      def skipped_result(domain)
        state = domain.verification_state
        logger.info 'Domain verification skipped: no organization', domain: domain.display_domain

        Result.new(
          domain: domain,
          previous_state: state,
          current_state: state,
          dns_validated: false,
          ssl_ready: nil,
          is_resolving: nil,
          persisted: false,
          error: nil,
          skipped: true,
        )
      end

      # Verify multiple domains, paced by the strategy (or the caller's
      # explicit rate_limit)
      #
      # @return [BulkResult] Aggregated results
      def verify_bulk
        start_time = Time.now
        results    = []
        pause      = 0.0

        @domains.each_with_index do |domain, index|
          sleep(pause) if index.positive? && pause.positive?

          result = verify_single(domain)
          results << result

          # The wait before the next domain follows the strategy that just
          # ran: its provider is the one that was just called.
          pause = (@rate_limit.nil? ? strategy_for(domain).bulk_rate_limit : @rate_limit).to_f
        end

        duration = Time.now - start_time

        BulkResult.new(
          total: results.size,
          verified_count: results.count { |r| r.dns_validated },
          failed_count: results.count { |r| !r.success? },
          skipped_count: results.count(&:skipped),
          indeterminate_count: results.count { |r| r.dns_indeterminate },
          demoted_count: results.count { |r| r.demoted? },
          confirmation_expired_count: results.count { |r| r.confirmation_expired },
          results: results,
          duration_seconds: duration.round(2),
        )
      end

      # Validate domain ownership via TXT record
      #
      # @param domain [Onetime::CustomDomain]
      # @return [Hash] { validated: Boolean or nil, message: String, data: Hash }
      def validate_ownership(domain)
        result = strategy.validate_ownership(domain)
        logger.debug 'DNS validation result',
          domain: domain.display_domain,
          validated: result[:validated]
        result
      rescue StandardError => ex
        logger.error 'DNS validation error',
          domain: domain.display_domain,
          error: ex.message
        # An exception is ours or the provider's, never evidence about the
        # customer's DNS: indeterminate, so the stored flag is left alone and
        # the confirmation window bounds how long that can last.
        { validated: nil, indeterminate: true, message: ex.message, data: nil }
      end

      # Warn on the outcomes an operator needs to find without a console
      # session: an indeterminate TXT check (verified left untouched, or
      # withdrawn once the confirmation window ran out) and a demotion out of
      # :verified. The raw strategy payload rides along so the failure modes
      # can be told apart from the log line alone.
      #
      # @param result [Result]
      # @param dns_result [Hash]
      # @param window [ConfirmationWindow]
      def log_notable_outcome(result, dns_result, window)
        if result.override_held
          logger.info 'DNS validation failed; verified held by operator override',
            domain: result.domain.display_domain,
            message: dns_result[:message]
        end

        if result.confirmation_expired
          logger.warn 'DNS validation indeterminate past the confirmation window; verified withdrawn',
            domain: result.domain.display_domain,
            unconfirmed_since: window.unconfirmed_since,
            last_confirmed_at: window.last_confirmed_at,
            max_age: window.max_age,
            persisted: result.persisted,
            message: dns_result[:message]
        elsif result.dns_indeterminate
          logger.warn 'DNS validation indeterminate; verified left unchanged',
            domain: result.domain.display_domain,
            state: result.current_state,
            message: dns_result[:message],
            data: dns_result[:data]
        end

        return unless result.demoted?

        logger.warn 'Domain demoted from verified',
          domain: result.domain.display_domain,
          previous_state: result.previous_state,
          current_state: result.current_state,
          dns_validated: result.dns_validated,
          is_resolving: result.is_resolving,
          message: dns_result[:message],
          data: dns_result[:data]
      end

      # Whether the domain's ownership is verified once this check is
      # persisted: the TXT check passed now, or it failed and an operator
      # override holds, or it was indeterminate and the stored state stands
      # (unless the confirmation window has run out and withdraws it).
      #
      # @param domain [Onetime::CustomDomain]
      # @param dns_result [Hash]
      # @param window [ConfirmationWindow]
      # @return [Boolean]
      def ownership_verified_after?(domain, dns_result, window)
        case dns_result[:validated]
        when true then true
        when false then override_held?(domain, dns_result)
        else domain.verified == true && !window.expired?
        end
      end

      # A provider status read can describe a host that another verification
      # is about to delete. Keep the read and the save under the same name
      # lease as provisioning and cleanup. A busy lease skips the provider
      # read and the full save: that copy could carry a vhost blob the lease
      # owner is clearing. The TXT result is still stored
      # (persist_ownership_result), so the outcome the caller reports matches
      # the record. :name_lock_busy on the status marks such a run; the
      # result carries it as vhost_check_skipped.
      def status_and_persistence_under_name_lease(domain, dns_result, window, provision:)
        lock  = Onetime::CustomDomain.vhost_lock(domain.display_domain)
        lease = SenderIdentityLease.new(lock, label: 'Domain vhost')
        unless lease.acquire
          status = vhost_absent_result('Virtual host provisioning already in progress').merge(name_lock_busy: true)
          return [status, persist_ownership_result(domain, dns_result, window)]
        end

        outcome = nil
        lease.protect do |guard|
          status  = check_status(domain, provision: provision, lease: guard)
          guard.check!
          outcome = [status, persist_changes(domain, dns_result, status, window)]
        end
      rescue SenderIdentityLease::Lost => ex
        # protect checks the lease once more after the block. A loss found
        # there comes after the save: the record carries this run's result,
        # and reporting a failed run would hide a promotion or a demotion
        # that is stored.
        if outcome&.last == true
          logger.warn 'Domain vhost verification lock lost after the result was saved',
            domain: domain.display_domain,
            error: ex.message
          return outcome
        end

        logger.error 'Domain vhost verification lock lost', domain: domain.display_domain, error: ex.message
        raise
      end

      # Check SSL and resolution status
      #
      # The virtual host at the certificate provider is created here, not
      # when the domain is added, and only once ownership is verified
      # (+provision+). Until then a provider that has no virtual host for the
      # name answers with :vhost_absent, a known state rather than a failed
      # read, so nothing is stored for it and no staleness is recorded.
      #
      # @param domain [Onetime::CustomDomain]
      # @param provision [Boolean] whether a missing virtual host may be created
      # @return [Hash] { ready: Boolean, has_ssl: Boolean/nil, is_resolving: Boolean/nil, ... }
      def check_status(domain, provision:, lease: nil)
        skipped = tls_probe_skipped_result(domain)
        return skipped if skipped

        result = strategy.check_status(domain)

        if vhost_not_found?(result)
          unless provision
            reason = 'Virtual host not created in dry-run mode'
            reason = 'Virtual host not created until ownership is verified' if @persist
            logger.info reason,
              domain: domain.display_domain
            return vhost_absent_result(reason)
          end

          logger.info 'Vhost not found, attempting to create',
            domain: domain.display_domain
          ensure_vhost_exists(domain, lease: lease)

          result = strategy.check_status(domain)
        end

        logger.debug 'Status check result',
          domain: domain.display_domain,
          ready: result[:ready],
          is_resolving: result[:is_resolving]

        result
      rescue SenderIdentityLease::Lost
        raise
      rescue StandardError => ex
        logger.error 'Status check error',
          domain: domain.display_domain,
          error: ex.message
        { ready: false, has_ssl: nil, is_resolving: nil, message: ex.message }
      end

      # With skip_tls_probe_on_failure or within tls_probe_cooldown, the
      # status for a Caddy on-demand domain whose certificate issuance has a
      # current failure, in place of the probe; else nil.
      #
      # The probe opens a TLS handshake to the domain. While no certificate
      # exists, that handshake makes Caddy start a new ACME order, which
      # fails again for the same reason (a CAA record, DNS) and counts
      # toward the CA's limit on failed validations (see
      # TLS_PROBE_COOLDOWN). The failure record already says the certificate
      # is missing and why.
      #
      # The name is still looked up, with no connection
      # (CaddyOnDemandStrategy#check_resolution), so `resolving` and the
      # blob's status are stored as after any check that knows is_resolving.
      # Otherwise a skipped check would leave `resolving` as an earlier run
      # stored it, and the ACME ask endpoint requires `resolving` before
      # Caddy may obtain a certificate. When the lookup could not tell,
      # nothing is stored and no failed read is recorded (#persist_changes).
      #
      # A failed renewal is left to the probe: the domain still has a
      # certificate, which the handshake gets without a new order.
      #
      # @param domain [Onetime::CustomDomain]
      # @return [Hash, nil]
      def tls_probe_skipped_result(domain)
        return nil unless @skip_tls_probe_on_failure || @tls_probe_cooldown
        return nil unless defined?(Onetime::DomainValidation::CaddyOnDemandStrategy) &&
                          strategy.is_a?(Onetime::DomainValidation::CaddyOnDemandStrategy)

        failure = domain.initial_certificate_failure
        return nil unless failure

        retry_at = @skip_tls_probe_on_failure ? nil : cooldown_end(failure[:failed_at])
        return nil unless @skip_tls_probe_on_failure || retry_at

        reason = failure[:reason]
        logger.info 'TLS probe skipped: certificate issuance failure is current',
          domain: domain.display_domain,
          reason: reason,
          retry_at: retry_at
        strategy.check_resolution(domain).merge(
          ready: false,
          has_ssl: false,
          tls_probe_skipped: true,
          tls_probe_retry_at: retry_at,
          message: "Certificate issuance failed (#{reason}); TLS probe skipped",
        )
      end

      # When the cooldown that began with a failure ends, or nil when none is
      # running. The failure has the time of Caddy's event, from another
      # host's clock: one dated ahead of ours counts as just now, and one
      # ahead by the whole cooldown or more starts none.
      #
      # @param failed_at [Integer] epoch seconds
      # @return [Integer, nil] epoch seconds
      def cooldown_end(failed_at)
        now = OT.now.to_i
        return nil if (now - failed_at).abs >= @tls_probe_cooldown

        [failed_at, now].min + @tls_probe_cooldown
      end

      # No virtual host at the provider, and none created by this check: a
      # known state, so persist_changes stores nothing for it and records no
      # failed read.
      #
      # @param reason [String]
      # @return [Hash]
      def vhost_absent_result(reason)
        { ready: false, has_ssl: nil, is_resolving: nil, vhost_absent: true, message: reason }
      end

      # Check if the result indicates vhost was not found (404 from Approximated)
      #
      # @param result [Hash]
      # @return [Boolean]
      def vhost_not_found?(result)
        return false unless result.is_a?(Hash)

        message = result[:message].to_s
        message.include?('Could not find Virtual Host')
      end

      # Ensure the vhost exists in the SSL provider
      #
      # The copy was loaded before the TXT check. A domain removed in the
      # meantime (Domains::Teardown deleted the record and its virtual host)
      # or moved to another organization gets no new virtual host from it.
      # The record is read again before the provider call and again after
      # it, before the save, as persist_changes does: a save of this copy
      # would otherwise move a transferred record back to its old
      # organization, and persist_changes would then find it stored for that
      # organization.
      #
      # Teardown and Transfer now use this name lease too. Direct destroy!
      # calls can still remove the record during a provider call, so the
      # post-call checks and orphan cleanup remain necessary. A replacement
      # verification cannot read or store this host until cleanup finishes.
      #
      # A verification that cannot take the name lock never reads the
      # provider's status; it answers without a virtual host.
      #
      # The virtual host is deleted with the strategy that created it. The
      # one #strategy answers can change in between: the copy reads its
      # override again before the save (current_strategy!).
      #
      # @param domain [Onetime::CustomDomain]
      def ensure_vhost_exists(domain, lease:)
        ensure_vhost_exists_under_lease(domain, strategy, lease)
      end

      # Keep the provider call, ownership check, and any cleanup under one
      # name-scoped lease. Another verification cannot provision a new
      # registration's virtual host between our ownership check and delete.
      def ensure_vhost_exists_under_lease(domain, vhost_strategy, lease)
        unless domain.still_stored_for_org?
          logger.warn 'Domain removed or moved during verification; vhost not created',
            domain: domain.display_domain
          return
        end

        result = vhost_strategy.request_certificate(domain)
        finish_vhost_request(domain, vhost_strategy, lease, result)
      rescue SenderIdentityLease::Lost
        # Never resume under a new lease. The name may already have another
        # owner. Preserve the provider receipt separately from the domain.
        Domains::InspectVhost.record_lease_loss(domain, result)
        raise
      rescue StandardError => ex
        logger.error 'Error creating vhost',
          domain: domain.display_domain,
          error: ex.message
      end

      def finish_vhost_request(domain, vhost_strategy, lease, result)
        lease.check!

        if %w[requested success].include?(result[:status])
          logger.info 'Created vhost', domain: domain.display_domain
          return discard_orphaned_vhost(domain, vhost_strategy, lease) unless domain.still_stored_for_org?

          # Store the vhost data if returned and persistence is enabled
          if @persist && result[:data]
            domain.vhost   = result[:data].to_json
            domain.updated = OT.now.to_i
            current_strategy!(domain)
            domain.save
          end
        else
          logger.warn 'Failed to create vhost',
            domain: domain.display_domain,
            message: result[:message]
        end
      rescue Onetime::RecordNotFound
        # CustomDomain::IdentityGuard refused the save: the record was
        # removed after the last read, and the virtual host just created
        # belongs to no record, or it moved, and the virtual host is kept.
        discard_vhost_of_removed_record(domain, vhost_strategy, lease)
      end

      # Persist verification changes to the domain.
      #
      # Atomic update: persist a field only when the originating call returned
      # authoritative data. Mixing stale and fresh state caused issue #3080
      # (vhost stayed green while resolving flipped to "false" on API failure).
      #
      # Fresh-data indicators:
      #   :data present — active strategy returned a payload (Approximated 200,
      #                   or the Caddy on-demand probe with a known is_resolving)
      #   :mode present — the strategy's own answer, no provider call to fail
      #
      # Status has two nil-guards. `resolving` is skipped here when
      # :is_resolving is nil. has_ssl has no field of its own: it is stored
      # inside the `vhost` blob, so a strategy that does not know it must
      # leave :data out or carry the stored value into it
      # (CaddyOnDemandStrategy#check_status does the latter). A status
      # result with neither :data nor :mode changes nothing and records the
      # failed check in vhost_fetch_failed_at.
      #
      # A 200 is not enough for ownership_verified: the strategy returns validated: nil
      # when the upstream checker answered but its own DNS lookup failed
      # (indeterminate). That is not evidence about the customer's DNS, so the
      # stored flag is left alone — neither promoted nor demoted. The one
      # exception is bounded by time: ConfirmationWindow withdraws ownership_verified
      # once every check has been indeterminate for longer than its max age.
      #
      # @param domain [Onetime::CustomDomain]
      # @param dns_result [Hash]
      # @param status_result [Hash]
      # @param window [ConfirmationWindow]
      # @return [Boolean] Whether changes were saved
      def persist_changes(domain, dns_result, status_result, window)
        # The checks before this call can take seconds (upstream calls) and a
        # bulk run minutes. A domain removed or moved to another organization
        # in the meantime must not be written back by this copy. Checked here,
        # before ownership_verified! (a fast writer that writes at once), and
        # again just before the save. A removal or move after the last check
        # is refused by CustomDomain::IdentityGuard (RecordNotFound, rescued
        # below): the save and the fast writer both check the stored record
        # under WATCH.
        return skip_orphaned_write(domain) unless domain.still_stored_for_org?

        apply_ownership_result(domain, dns_result, window)

        # A skipped probe stores what its lookup learned (:mode, :data). When
        # that lookup could not tell, both the cached status and its last
        # read failure are left untouched. An absent vhost is a successful
        # lookup.
        if status_result[:data] || status_result[:mode] || status_result[:vhost_absent]
          domain.vhost                 = status_result[:data].to_json if status_result[:data]
          unless status_result[:is_resolving].nil?
            domain.resolving = status_result[:is_resolving]
          end
          domain.vhost_fetch_failed_at = nil
        elsif !status_result[:tls_probe_skipped]
          domain.vhost_fetch_failed_at = OT.now.to_i
        end

        domain.updated = OT.now.to_i
        current_strategy!(domain)
        return skip_orphaned_write(domain) unless domain.still_stored_for_org?

        domain.save

        true
      rescue StandardError => ex
        logger.error 'Failed to persist changes',
          domain: domain.display_domain,
          error: ex.message
        false
      end

      # Applies the TXT result to the domain: ownership_verified is written
      # at once (a guarded fast writer), the other ownership fields are set
      # in memory for the caller to save.
      #
      # @param domain [Onetime::CustomDomain]
      # @param dns_result [Hash]
      # @param window [ConfirmationWindow]
      def apply_ownership_result(domain, dns_result, window)
        if (dns_result[:data] || dns_result[:mode]) && !dns_result[:validated].nil? &&
           !override_held?(domain, dns_result)
          domain.ownership_verified! dns_result[:validated]
          if dns_result[:mode] == 'passthrough'
            # Passthrough is an operator policy, not a TXT ownership result.
            # End any stale unconfirmed run without inventing confirmation
            # metadata or replacing an explicit operator override.
            window.record_skipped
          else
            # DNS has now proven ownership itself; the operator's assertion is
            # no longer what holds the flag, so later failures demote normally.
            domain.verified_by_override = false if dns_result[:validated]
            window.record_settled(dns_result[:validated], proven: strategy.proves_ownership?)
          end
        else
          window.record_unsettled
        end
      end

      # Stores the TXT result alone, for a run that could not take the name
      # lease. Whoever has the lease (another verification, a removal, a
      # transfer, the orphaned-vhost chore) is changing the virtual host of
      # this name, so the virtual host fields are left to it and this copy is
      # not saved in full. Only the ownership fields this result changed are
      # written, through partial writes that CustomDomain::IdentityGuard
      # refuses for a removed or moved record (RecordNotFound, rescued
      # below).
      #
      # Another verification that has the lease saves its whole copy
      # afterwards and replaces these fields with its own TXT result. The
      # same happens to a check that finished just before that verification
      # took the lease. Domains::Transfer writes org_id and the timestamp
      # alone, so these fields stay as stored when it has the lease.
      #
      # @param domain [Onetime::CustomDomain]
      # @param dns_result [Hash]
      # @param window [ConfirmationWindow]
      # @return [Boolean] Whether the result was saved
      def persist_ownership_result(domain, dns_result, window)
        return skip_orphaned_write(domain) unless domain.still_stored_for_org?

        before         = OWNERSHIP_STATE_FIELDS.to_h { |name| [name, domain.public_send(name)] }
        apply_ownership_result(domain, dns_result, window)
        changed        = OWNERSHIP_STATE_FIELDS.reject { |name| domain.public_send(name) == before[name] }
        domain.updated = OT.now.to_i
        domain.save_fields(*changed, :updated)

        true
      rescue StandardError => ex
        logger.error 'Failed to persist the ownership result',
          domain: domain.display_domain,
          error: ex.message
        false
      end

      # @return [false]
      def skip_orphaned_write(domain)
        logger.warn 'Domain removed or moved during verification; result not saved',
          domain: domain.display_domain
        false
      end

      # The record changed while the provider created its virtual host. A
      # record moved to another organization still exists and the virtual
      # host serves it. A removed one has no virtual host left after
      # Teardown, except the one just created: it is deleted, unless another
      # record has registered the name since, which the virtual host (keyed
      # by name) now serves. A failed read raises, and the virtual host is
      # kept (see the rescue in ensure_vhost_exists).
      #
      # A new registration may appear between the check and delete. Its
      # verification cannot create a virtual host while this lease is
      # active, but it can read and store the one deleted here (see
      # ensure_vhost_exists). The lease is checked again just before the
      # delete: without it the delete is not exclusive, and Lost stops it.
      #
      # @param vhost_strategy [Onetime::DomainValidation::BaseStrategy] the
      #   strategy that created the virtual host
      # @param lease [SenderIdentityLease] the name lease taken for this call
      # @return [false]
      # @raise [SenderIdentityLease::Lost]
      def discard_orphaned_vhost(domain, vhost_strategy, lease)
        return skip_orphaned_write(domain) if domain.exists?
        return skip_orphaned_write(domain) if Onetime::CustomDomain.record_for_display_domain(domain.display_domain)

        lease.check!
        result  = vhost_strategy.delete_vhost(domain)
        outcome = result.is_a?(Hash) && result[:deleted] == true ? 'deleted' : 'not deleted'
        logger.warn "Domain removed during verification; the vhost created for it was #{outcome}",
          domain: domain.display_domain,
          message: result.is_a?(Hash) ? result[:message] : nil
        false
      end

      # discard_orphaned_vhost from a rescue clause, where an error it raises
      # (a failed read, a provider error) would leave the method: logged
      # instead, and the virtual host is kept.
      #
      # @return [false]
      def discard_vhost_of_removed_record(domain, vhost_strategy, lease)
        discard_orphaned_vhost(domain, vhost_strategy, lease)
      rescue SenderIdentityLease::Lost
        raise
      rescue StandardError => ex
        logger.error 'Error deleting the vhost of a removed domain',
          domain: domain.display_domain,
          error: ex.message
        false
      end

      # A Colonel override is an operator's standing assertion of ownership for
      # domains DNS checks cannot reach (private networks, a broken upstream
      # checker). A failed check must not undo it on the next refresh run; only
      # the operator (override to false) or a passing check clears it.
      #
      # @param domain [Onetime::CustomDomain]
      # @param dns_result [Hash]
      # @return [Boolean]
      def override_held?(domain, dns_result)
        dns_result[:validated] == false && domain.verified_by_override == true
      end

      # Enqueue a background favicon fetch for a freshly-verified domain.
      #
      # Gated by the jobs.favicon_fetch.enabled feature flag (default off) and
      # fully isolated: any failure here is logged and swallowed so it can never
      # break verification. When jobs are disabled the Publisher runs the fetch
      # operation inline; either way this call must not raise.
      #
      # @param domain [Onetime::CustomDomain]
      def enqueue_favicon_fetch(domain)
        return unless OT.conf.get('jobs.favicon_fetch.enabled') == true

        Onetime::Jobs::Publisher.enqueue_favicon_fetch(domain.identifier)
      rescue StandardError => ex
        logger.error 'Failed to enqueue favicon fetch',
          domain: domain&.display_domain,
          error: ex.message,
          error_class: ex.class.name
      end

      # @return [SemanticLogger::Logger] Logger instance
      def logger
        @logger ||= Onetime.get_logger('Operations')
      end
    end
  end
end
