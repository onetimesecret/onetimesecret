# apps/api/v2/logic/secrets/burn_secret.rb
#
# frozen_string_literal: true

require 'onetime/security/no_client_ip'
require 'onetime/security/passphrase_rate_limiter'

module V2::Logic
  module Secrets
    using Familia::Refinements::TimeLiterals

    # Burn Secret
    #
    # @api Permanently destroys a secret before its expiration time. Requires
    #   the receipt identifier, continue set to true to confirm the burn, and
    #   a passphrase if one was set. Returns the receipt record with related
    #   URLs. success is true when this request burned the secret, and false
    #   when the secret was already revealed, burned or expired. For a guest
    #   while the guest receipt route is off, the answer to a burn has
    #   success and details and no record, and a burn of a secret that was
    #   already revealed, burned or expired is refused with 403.
    #
    # SECURITY NOTE: Ownership Not Required
    # =====================================
    # This endpoint intentionally does NOT check ownership. Any user (or anonymous
    # visitor) with the receipt identifier can burn a secret. This is by-design for
    # the one-time secret sharing model:
    #
    # - The receipt URL is the credential for accessing/burning the secret
    # - Secrets are meant to be burned by the recipient, not the creator
    # - Passphrase protection provides an additional layer if needed
    # - The secret creator shares the receipt URL and trusts the recipient
    #
    # If ownership-restricted burning is desired, use the owner-facing burn
    # endpoint on the receipt page (which requires session authentication).
    class BurnSecret < V2::Logic::Base
      include Onetime::LoggerMethods
      include Onetime::Logic::GuestRouteGating
      include Onetime::Security::PassphraseRateLimiter
      include ActorAttribution

      SCHEMAS = { response: 'burnSecret' }.freeze

      attr_reader :identifier, :passphrase, :continue, :receipt, :secret, :correct_passphrase, :greenlighted

      def process_params
        @identifier = sanitize_identifier(route_param('identifier'))
        @receipt    = Onetime::Receipt.load identifier
        @passphrase = params['passphrase'].to_s
        @continue   = [true, 'true'].include?(params['continue'])
      end

      def raise_concerns
        require_guest_route_enabled!(:burn)
        require_entitlement!('api_access')
        raise OT::MissingSecret if receipt.nil?

        # A burn is destructive, so it runs only on an explicit continue=true.
        # Without one, this used to answer 200 with the secret untouched and a
        # "Secret burned" title, and a client reading the status reported a
        # burn that never happened (#4878). Refused here, ahead of the
        # passphrase gate, so every uncommitted request gets the same answer
        # whatever its guess and never touches rate-limit state.
        unless continue
          raise_form_error 'Set continue to true to burn this secret',
            field: :continue,
            error_type: :missing
        end

        # A burn of a secret that is already gone destroys nothing and
        # answers with the receipt, so it is a read of the receipt. A guest
        # needs the receipt route for it, as for every other receipt read.
        require_guest_route_enabled!(:receipt) if potential_secret.nil?

        # Check passphrase rate limit before allowing passphrase attempts.
        # Burn is the same brute-force oracle as show/reveal: each wrong
        # guess confirms the passphrase is wrong, and a correct guess
        # destroys the secret. The gate belongs here, alongside ShowSecret's
        # and RevealSecret's, so it cannot be stranded behind a guard clause
        # that a later edit to #process moves ahead of it.
        check_passphrase_rate_limit!(potential_secret.identifier, passphrase_client_ip) if potential_secret&.has_passphrase?
      end

      def process # rubocop:disable Metrics/PerceivedComplexity
        return secret_gone_data unless potential_secret

        # Verify the passphrase ONLY on a committed burn (continue=true): a
        # request that is not going through with the burn must never learn
        # whether a guess was right, and never accrues or clears rate-limit
        # state -- nothing was checked. raise_concerns already refuses such a
        # request; the fold below keeps process safe on its own.
        #
        # `continue` is the parsed boolean (true / 'true' only), never the raw
        # param: the raw value treats any non-empty string as truthy, so a
        # deliberate `continue=false` would burn the secret anyway. Folding it
        # into correct_passphrase also keeps the wrong-passphrase branch below
        # from firing on a request that never committed to the burn.
        #
        # The attempt is counted BEFORE the check, so parallel guesses cannot all
        # be verified ahead of the lockout. Raises LimitExceeded when the budget
        # is spent. A wrong guess keeps its reservation as the recorded failure.
        attempt_count       = reserve_passphrase_attempt!(potential_secret.identifier, passphrase_client_ip) if continue && potential_secret.has_passphrase?
        @correct_passphrase = continue && (!potential_secret.has_passphrase? || potential_secret.passphrase?(passphrase))

        # Clear any rate limit state on a correct passphrase, including when the
        # secret is no longer viewable: the reservation above must not be left
        # behind as a failure.
        clear_passphrase_rate_limit!(potential_secret.identifier, passphrase_client_ip) if correct_passphrase && potential_secret.has_passphrase?

        viewable      = potential_secret.viewable?
        @greenlighted = viewable && correct_passphrase

        secret_logger.debug 'Secret burn initiated',
          {
            receipt_identifier: receipt.shortid,
            secret_identifier: potential_secret.shortid,
            viewable: viewable,
            has_passphrase: potential_secret.has_passphrase?,
            # nil when continue=false: the guess was never checked.
            passphrase_correct: (correct_passphrase if continue),
            continue: continue,
            # extid, never custid: custid holds the email address on legacy
            # (pre-v0.22) records, which would put PII in the payload.
            user_id: cust&.extid,
          }

        if greenlighted
          @secret = potential_secret

          # Attribute the burn BEFORE burned! consumes the secret: owner?(cust)
          # reads the still-in-memory owner_id, so the 'burned' audit event
          # records who acted (#3639). Anonymous guard in lifecycle_actor_context.
          actor_context = lifecycle_actor_context(secret)

          # Gate all bookkeeping on winning the atomic burn claim: burned!
          # returns true only for the single caller that flips the state. When
          # a concurrent reveal or burn already consumed the secret, this
          # request lost the race -- it must not count the burn, log success,
          # or report success to the client.
          @greenlighted = secret.burned!(actor_context: actor_context)

          # burned! cascades through its own freshly loaded receipt, so the
          # instance from process_params still holds the pre-burn state
          # (state: new, is_burned: false). Reload it so success_data reports
          # what was persisted (#4835): burned for the winner, and whatever
          # the concurrent winner left (e.g. revealed) for a loser.
          persisted_receipt = Onetime::Receipt.load(receipt.identifier)

          if greenlighted
            owner = secret.load_owner
            owner&.increment_field :secrets_burned unless owner&.anonymous?
            Onetime::Customer.secrets_burned.increment

            secret_logger.info 'Secret burned successfully',
              {
                secret_identifier: secret.shortid,
                receipt_identifier: receipt.shortid,
                owner_id: owner&.extid,
                user_id: cust&.extid,
                action: 'burn',
                result: :success,
              }
          else
            secret_logger.warn 'Burn failed - secret already consumed',
              {
                secret_identifier: secret.shortid,
                receipt_identifier: receipt.shortid,
                user_id: cust&.extid,
                action: 'burn',
                result: :already_consumed,
              }
            answer_without_secret!
          end

          # The receipt expired or was deleted while the burn ran. The
          # in-memory instance still shows the pre-burn state and a link to
          # the destroyed secret, and saving it would recreate the record.
          # Answer as a follow-up fetch would: not found. A winner's
          # bookkeeping above has already run, because the secret is destroyed
          # regardless of what is left to report.
          raise OT::MissingSecret if persisted_receipt.nil?

          @receipt = persisted_receipt

        elsif continue && !correct_passphrase
          # Refuse the burn; the attempt is already counted. Only a committed burn
          # reaches this branch: without the continue guard a probe with a
          # wrong guess raised while a right one did not, which leaked the
          # verdict through the HTTP status alone.
          secret_logger.warn 'Burn failed - incorrect passphrase',
            {
              receipt_identifier: receipt.shortid,
              secret_identifier: potential_secret.shortid,
              user_id: cust&.extid,
              action: 'burn',
              result: :passphrase_failed,
              attempt_count: attempt_count,
            }

          message = I18n.t('web.COMMON.error_passphrase', locale: locale, default: 'Incorrect passphrase')
          raise_form_error message

        elsif !viewable
          # A reveal or a burn consumed the secret after raise_concerns
          # loaded it. The instance from process_params predates that, so it
          # is loaded again, as after a burn that loses the claim above.
          answer_without_secret!
          reload_receipt!
        end

        success_data
      end

      def success_data
        # The record is a read of the receipt. A guest gets it only while the
        # guest receipt route is on, as from the receipt view. Without the
        # route the answer is the outcome of the burn and nothing else.
        return outcome_data unless guest_route_enabled?(:receipt)

        # Get base receipt attributes
        attributes = receipt.safe_dump

        # Same share-link gate as ShowReceipt: no link (or bearer key) for a
        # provenance that withholds it, e.g. an incoming secret answered with
        # continue=false, or for a burned secret with nothing left to link to.
        # A receipt can still name a secret that is gone: in a state that no
        # transition marks, or before the request that consumed the secret has
        # moved it. No secret, no link.
        link_visible = receipt.share_link_available? && !potential_secret.nil?

        # secret_identifier as its own field follows ShowReceipt's stricter
        # rule: only while the receipt still offers the secret (no passphrase,
        # not previewed). share_url keeps the id either way, as ShowReceipt's
        # does. After a burn, link_visible is already false.
        attributes.delete(:secret_identifier) unless link_visible && receipt.offers_secret?(potential_secret)

        # Resolve the domain for URL generation: use the custom domain
        # the secret was created on when available, otherwise canonical.
        domain     = if domains_enabled && !receipt.share_domain.to_s.empty?
                   receipt.share_domain
                 else
                   site_host
                 end
        domain_uri = [base_scheme, domain].join

        # Add required URL fields
        attributes.merge!(
          {
            # secret_state: 'burned',
            natural_expiration: natural_duration(receipt.default_expiration.to_i),
            expiration: (receipt.default_expiration.to_i + receipt.created.to_i),
            expiration_in_seconds: receipt.default_expiration.to_i,
            share_path: (build_path(:secret, receipt.secret_identifier) if link_visible),
            burn_path: build_path(:receipt, receipt.identifier, 'burn'),
            receipt_path: build_path(:receipt, receipt.identifier),
            metadata_path: build_path(:receipt, receipt.identifier), # V2 backward-compat alias
            share_url: (build_url(domain_uri, build_path(:secret, receipt.secret_identifier)) if link_visible),
            receipt_url: build_url(domain_uri, build_path(:receipt, receipt.identifier)),
            metadata_url: build_url(domain_uri, build_path(:receipt, receipt.identifier)), # V2 backward-compat alias
            burn_url: build_url(domain_uri, build_path(:receipt, receipt.identifier, 'burn')),
          },
        )

        {
          success: greenlighted,
          record: attributes,
          details: answer_details(with_receipt: true),
        }
      end

      private

      # The answer for a guest while the guest receipt route is off: success
      # and details, and no record key. The secret is burned when success is
      # true, because the burn route decides that and the receipt route does
      # not. A request that burns nothing does not get this answer: it is
      # refused in raise_concerns and in answer_without_secret!.
      def outcome_data
        {
          success: greenlighted,
          details: answer_details(with_receipt: false),
        }
      end

      # The details of the answer. Only the last three depend on the receipt.
      # In an answer with no record they are false, so that the answer gives
      # nothing of the receipt.
      def answer_details(with_receipt:)
        {
          type: 'record',
          title: greenlighted ? 'Secret burned' : 'Secret not burned',
          display_lines: 0,
          display_feedback: false,
          no_cache: true,
          view_count: 0,
          has_passphrase: false,
          can_decrypt: false,
          show_secret: false,
          show_secret_link: false,
          show_receipt_link: false, # maintain public API
          show_receipt: with_receipt, # true with a record: maintain public API
          show_recipients: with_receipt && !receipt.recipients.to_s.empty?,
          is_orphaned: with_receipt && receipt.state?(:orphaned),
        }
      end

      # The secret behind the receipt, loaded once and memoized: raise_concerns
      # needs it for the rate-limit gate and #process needs it again. nil when
      # the secret is already gone (revealed, burned, or expired).
      def potential_secret
        return @potential_secret if defined?(@potential_secret)

        @potential_secret = receipt&.load_secret
      end

      # The answer when the secret is gone before the request arrives: the
      # request burned nothing, so it gets what a burn that loses the race
      # in #process gets, success false and the persisted receipt. The two
      # differ only in timing. No passphrase is checked, because nothing is
      # left to check it against, and no burn bookkeeping runs.
      #
      # A secret that expired leaves its receipt in a live state until a
      # request marks it. It is marked here as the receipt view marks it, so
      # the answer gives the state that a follow-up fetch gives. Each
      # transition is a compare-and-set from a live state: a receipt that a
      # reveal or a burn has moved stays as it is.
      #
      # The instance from process_params can predate the reveal or burn that
      # consumed the secret, and would give the earlier state and a link to
      # the destroyed secret, so the receipt is loaded again. A receipt that
      # is gone as well answers not found, as a follow-up fetch would.
      def secret_gone_data
        @greenlighted = false
        receipt.secret_expired? ? receipt.expired! : receipt.orphaned!
        reload_receipt!

        success_data
      end

      # The secret was consumed by another request while this one ran, so this
      # one burned nothing and its answer is a read of the receipt. It gets
      # what a request that starts after the secret is gone gets: a guest
      # needs the receipt route (see raise_concerns), and the answer has no
      # link. The other request may not have moved the receipt yet, so the
      # receipt is not marked here and its link is withheld on the secret's
      # account, not on the receipt's state.
      def answer_without_secret!
        require_guest_route_enabled!(:receipt)
        @potential_secret = nil
      end

      def reload_receipt!
        persisted_receipt = Onetime::Receipt.load(receipt.identifier)
        raise OT::MissingSecret if persisted_receipt.nil?

        @receipt = persisted_receipt
      end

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
    end
  end
end
