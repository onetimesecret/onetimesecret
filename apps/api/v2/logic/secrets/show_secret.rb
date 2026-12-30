# apps/api/v2/logic/secrets/show_secret.rb
#
# frozen_string_literal: true

require 'onetime/security/no_client_ip'
require 'onetime/security/passphrase_rate_limiter'
require 'auth/operations/set_customer_verification'

module V2::Logic
  module Secrets
    using Familia::Refinements::TimeLiterals

    # Show Secret
    #
    # @api Retrieves a secret's metadata and optionally its decrypted content.
    #   When called with continue=true and the correct passphrase, the secret
    #   value is returned and the secret is consumed. Without continue, returns
    #   only metadata such as whether a passphrase is required -- and nothing
    #   about the submitted passphrase, which is not even checked in that case
    #   (see #process). The secret can only be viewed once.
    class ShowSecret < V2::Logic::Base
      include AccessTelemetry
      include ActorAttribution
      include Onetime::Logic::GuestRouteGating
      include Onetime::Security::PassphraseRateLimiter

      SCHEMAS = { response: 'secret' }.freeze

      attr_reader :identifier,
        :passphrase,
        :continue,
        :secret,
        :show_secret,
        :secret_value,
        :verification,
        :correct_passphrase,
        :display_lines,
        :one_liner,
        :is_owner,
        :has_passphrase,
        :secret_identifier,
        :share_domain

      def process_params
        @identifier = sanitize_identifier(route_param('identifier').to_s)
        @secret     = Onetime::Secret.load identifier
        @passphrase = params['passphrase'].to_s
        @continue   = params['continue'].to_s == 'true'
      end

      def raise_concerns
        require_guest_route_enabled!(:show)
        # continue=true reveals and consumes the secret, as the reveal route
        # does, so a guest needs the reveal toggle for it too.
        require_guest_route_enabled!(:reveal) if continue
        require_entitlement!('api_access')
        raise OT::MissingSecret if secret.nil? || !secret.viewable?

        # C10 fast-fail: when the boot-time verifier says the running SECRET
        # does not match this datastore, no decrypt can succeed — fail before
        # any reveal claim so no secret pays for the diagnosis. Gated on
        # continue (the reveal-intent signal) so metadata-only requests keep
        # answering; the claim rollback in Secret#reveal! is the backstop.
        raise Onetime::SecretUndecryptable if continue && Onetime.secret_verifier_state == :mismatch

        # Check passphrase rate limit before allowing passphrase attempts
        # This prevents brute-force attacks on secrets with passphrases
        check_passphrase_rate_limit!(secret.identifier, passphrase_client_ip) if secret.has_passphrase?
      end

      def process
        # Verify the passphrase ONLY on a committed reveal (continue=true): a
        # metadata-only request must never learn whether a guess was right, and
        # never accrues or clears rate-limit state -- nothing was checked.
        # Folding continue in here (rather than only into show_secret) is what
        # closes the oracle: correct_passphrase is false for every
        # metadata-only request, right guess or wrong.
        #
        # A non-empty guess is counted BEFORE it is checked, so parallel guesses
        # cannot all be verified ahead of the lockout. Gated on continue for the
        # same reason: a guess that was never checked is not an attempt.
        counted_attempt     = continue && secret.has_passphrase? && !passphrase.empty?
        reserve_passphrase_attempt!(secret.identifier, passphrase_client_ip) if counted_attempt
        @correct_passphrase = continue && (!secret.has_passphrase? || secret.passphrase?(passphrase))
        @show_secret        = secret.viewable? && correct_passphrase
        @verification       = secret.verification.to_s == 'true'
        @secret_identifier  = @secret.identifier

        # A wrong guess keeps its reservation as the recorded failure.
        clear_passphrase_rate_limit!(secret.identifier, passphrase_client_ip) if counted_attempt && correct_passphrase

        if show_secret
          owner = secret.load_owner

          # verify_owner/reveal_secret return secret.reveal!, which decrypts and
          # returns the plaintext ONLY to the single caller that won the atomic
          # burn-after-reading claim; a losing request gets nil and never
          # computes the plaintext at all.
          @secret_value = if verification
                            verify_owner(owner)
                          else
                            reveal_secret(owner)
                          end

          # No plaintext means we did not win the reveal (a concurrent request
          # already consumed the secret): do not present it as viewable.
          @show_secret = false if @secret_value.nil?
        end

        resolve_share_domain
        @has_passphrase = secret.has_passphrase?
        @display_lines  = calculate_display_lines
        @is_owner       = secret.owner?(cust)
        @one_liner      = one_liner

        # Fetching metadata must not advance the secret's lifecycle state
        # (GET is a safe method, #3633); the access is recorded on the
        # receipt's timeline instead. Lifecycle now only moves on a genuine
        # reveal or burn.
        #
        # Skip on a winning reveal: that access is already captured as the
        # `revealed` lifecycle event (which fans out to the org trail via
        # receipt.revealed!), so also recording `secret_get` here would
        # double-count the same request — one reveal would appear twice in
        # the trail and inflate the creator's access count with the
        # consumption itself. A metadata-only GET, a wrong passphrase, or a
        # lost reveal race all leave show_secret false and are recorded as a
        # genuine (non-consuming) access.
        record_access_telemetry('secret_get') unless show_secret

        success_data
      end

      def success_data
        return nil unless secret

        # correct_passphrase is not serialized: the verdict is a passphrase
        # oracle. See #process.
        ret = {
          record: secret.safe_dump,
          details: {
            continue: @continue,
            is_owner: @is_owner,
            show_secret: @show_secret,
            display_lines: @display_lines,
            one_liner: @one_liner,
          },
        }

        # Add the secret_value only if the secret is viewable
        ret[:record][:secret_value] = secret_value if show_secret && secret_value

        ret
      end

      def one_liner
        return if secret_value.to_s.empty? # return nil when the value is empty

        secret_value.to_s.scan("\n").empty?
      end

      private

      # Client IP for the per-secret+IP passphrase rate-limit tier (M-8). Sourced
      # from strategy_result metadata (set for both anonymous and authenticated
      # callers). A request with no client IP (otto 2.13: the trusted
      # X-Forwarded-For chain ended in a value the client can write) keys the
      # shared no-client-ip bucket: skipping the tier would leave only the
      # per-secret backstop, which one IP-less caller could then drive alone to
      # lock the recipient out. That bucket cannot lock a caller with an IP
      # (Onetime::Security::NoClientIp). Do NOT use session['ip_address'] here --
      # it is absent for the anonymous recipients who are the primary threat model.
      def passphrase_client_ip
        return unless respond_to?(:strategy_result)

        Onetime::Security::NoClientIp.subject_for(strategy_result&.metadata&.[](:ip))
      end

      def verify_owner(owner)
        # Gated on mailbox_verified?, not account_verified?: following the emailed link
        # is mailbox proof, so an owner stamped by payment/autoverify/legacy
        # provenance acquires it here (#4735) — unless the secret is the
        # email-change confirmation, which went to the PROPOSED address and
        # proves nothing about the current one (Customer#mailbox_proof_secret?).
        if anonymous_user? || (cust.custid == owner.custid && !owner.mailbox_verified?)
          # Stamped through the verification operation so the deferred
          # federated subscription claim runs here too, for a link sent to
          # the owner's current address and held to that address; a link
          # minted in simple mode and redeemed in full mode skips the stamp
          # and still reveals (SetCustomerVerification.record_mailbox_proof).
          #
          # The anonymous half of the gate has no already-verified guard, so
          # an anonymous caller used to rewrite the provenance of an owner who
          # already had mailbox proof ('colonel_admin', say) to 'email'. The
          # operation keeps the stored mailbox-proof stamp on that repeat
          # (SetCustomerVerification#mailbox_proof_reaffirmed?) and still
          # retries the claim; a stamp that is not mailbox proof
          # ('stripe_payment', 'autoverify') is still upgraded to 'email'.
          if owner.mailbox_proof_secret?(secret) &&
             Auth::Operations::SetCustomerVerification.record_mailbox_proof(owner, secret) == :other_address
            # Sent to an address that the account no longer has.
            raise_form_error I18n.t('web.COMMON.verification_not_valid', locale: @locale, default: 'Verification not valid')
          end
          # sess.clear wipes session data for this request. sess.destroy! does
          # not exist here — OT::Session::RackStore wraps Rack::Session::Abstract::PersistedSecure,
          # which exposes no public destroy method. clear is the correct call.
          # Skip for stateless auth (BasicAuth provides empty session)
          sess.clear unless sess.empty?
          # actor_context attributes the reveal (#3639); computed before reveal!
          # consumes the secret so owner?(cust) sees the in-memory owner_id.
          secret.reveal!(passphrase_input: passphrase, actor_context: lifecycle_actor_context(secret))
        else
          raise_form_error "You can't verify an account when you're already logged in."
        end
      end

      # Reveal-and-consume the secret so it can't be shown again. If a network
      # failure prevents the client from receiving the response, we deliberately
      # cannot show it again -- a feature, not a bug.
      #
      # NOTE: reveal! is destructive and runs before the response is generated,
      # so every returned value must be plucked from the secret before this
      # point. It returns the plaintext ONLY to the caller that won the atomic
      # reveal claim; a request that lost the race gets nil, so the shared-secret
      # counters are gated on winning to avoid inflating them on a lost race.
      def reveal_secret(owner)
        # actor_context attributes the reveal (#3639); computed before reveal!
        # consumes the secret so owner?(cust) sees the in-memory owner_id.
        plaintext = secret.reveal!(passphrase_input: passphrase, actor_context: lifecycle_actor_context(secret))
        return plaintext if plaintext.nil?

        owner&.increment_field :secrets_shared unless owner&.anonymous?
        Onetime::Customer.secrets_shared.increment
        plaintext
      end

      def resolve_share_domain
        domain = if domains_enabled && !secret.share_domain.to_s.empty?
                   secret.share_domain
                 else
                   site_host
                 end

        @share_domain = [base_scheme, domain].join
      end

      def calculate_display_lines
        v   = secret_value.to_s
        ret = ((80 + v.size) / 80) + v.scan("\n").size + 3
        ret > 30 ? 30 : ret
      end
    end
  end
end
