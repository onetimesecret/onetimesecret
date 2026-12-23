# apps/api/v1/logic/secrets/burn_secret.rb
#
# frozen_string_literal: true

require 'onetime/security/passphrase_rate_limiter'

module V1::Logic
  module Secrets

    using Familia::Refinements::TimeLiterals

    # V1 compat: uses load_owner (not load_customer). See ShowSecret
    # for rationale. The v0.24 model renamed the method.
    class BurnSecret < V1::Logic::Base
      include Onetime::Security::PassphraseRateLimiter
      include ActorAttribution

      attr_reader :key, :passphrase, :continue
      attr_reader :receipt, :secret, :correct_passphrase, :greenlighted

      def process_params
        @key = sanitize_identifier(params['key'])
        @receipt = Onetime::Receipt.load key
        @passphrase = params['passphrase'].to_s
        @continue = [true, 'true'].include?(params['continue'])
      end

      def raise_concerns

        raise OT::MissingSecret if receipt.nil?
      end

      def process
        potential_secret = @receipt.load_secret

        if potential_secret

          # Check passphrase rate limit before allowing passphrase attempts.
          # Burn is the same brute-force oracle as show/reveal: each wrong
          # guess confirms the passphrase is wrong, and a correct guess
          # destroys the secret.
          check_passphrase_rate_limit!(potential_secret.identifier, passphrase_client_ip) if potential_secret.has_passphrase?

          # Verify the passphrase ONLY on a committed burn (continue=true): a
          # request that is not going through with the burn must never learn
          # whether a guess was right, and never accrues or clears rate-limit
          # state -- nothing was checked.
          #
          # `continue` is the parsed boolean (true / 'true' only), never the
          # raw param: the raw value treats any non-empty string as truthy, so
          # a deliberate `continue=false` would burn the secret anyway. Folding
          # it into correct_passphrase also keeps the wrong-passphrase branch
          # below from firing on a request that never committed to the burn.
          #
          # The attempt is counted BEFORE the check, so parallel guesses cannot all
          # be verified ahead of the lockout. Raises LimitExceeded when the budget
          # is spent. A wrong guess keeps its reservation as the recorded failure.
          reserve_passphrase_attempt!(potential_secret.identifier, passphrase_client_ip) if continue && potential_secret.has_passphrase?
          @correct_passphrase = continue && (!potential_secret.has_passphrase? || potential_secret.passphrase?(passphrase))

          # Clear any rate limit state on a correct passphrase, including when the
          # secret is no longer viewable: the reservation above must not be left
          # behind as a failure.
          clear_passphrase_rate_limit!(potential_secret.identifier, passphrase_client_ip) if correct_passphrase && potential_secret.has_passphrase?

          viewable = potential_secret.viewable?
          @greenlighted = viewable && correct_passphrase

          if greenlighted
            @secret = potential_secret

            owner = secret.load_owner
            # Gate on winning the atomic burn claim: when a concurrent reveal
            # or burn already consumed the secret, burned! returns false and
            # this request must not count the burn nor report success (the
            # controller then renders its standard not-found response).
            @greenlighted = secret.burned!(actor_context: lifecycle_actor_context(secret))
            owner.increment_field(:secrets_burned) if greenlighted && owner && !owner.anonymous?
            # TODO:
            # Onetime::Customer.global.increment_field :secrets_burned

            # burned! cascades through its own freshly loaded receipt, so the
            # instance from process_params still holds the pre-burn state and
            # the destroyed secret's identifier. The controller renders
            # logic.receipt, so reload it (#4835). A receipt that expired or
            # was deleted mid-burn gets the same not-found answer a follow-up
            # fetch would; serializing the stale instance would report the
            # pre-burn state instead.
            persisted_receipt = Onetime::Receipt.load(receipt.identifier)
            raise OT::MissingSecret if persisted_receipt.nil?

            @receipt = persisted_receipt

          elsif continue && !correct_passphrase
            # Refuse the burn; the attempt is already counted. Only a committed burn
            # reaches this branch: without the continue guard a probe with a
            # wrong guess raised while a right one did not, which leaked the
            # verdict through the HTTP status alone.
            message = I18n.t('web.COMMON.error_passphrase', locale: locale, default: 'Incorrect passphrase')
            raise_form_error message

          end
        end
      end

      def success_data
        # Get base receipt attributes
        attributes = receipt.safe_dump

        # Same share-link gate as V2: no link to a consumed secret, and none
        # for a provenance that withholds it.
        link_visible = receipt.share_link_available?

        # Resolve the domain for URL generation: use the custom domain
        # the secret was created on when available, otherwise canonical.
        domain = if domains_enabled && !receipt.share_domain.to_s.empty?
                   receipt.share_domain
                 else
                   site_host
                 end
        domain_uri = [base_scheme, domain].join

        # Add required URL fields
        attributes.merge!({
          # secret_state: 'burned',
          natural_expiration: natural_duration(receipt.default_expiration.to_i),
          expiration: (receipt.default_expiration.to_i + receipt.created.to_i),
          expiration_in_seconds: (receipt.default_expiration.to_i),
          share_path: (build_path(:secret, receipt.secret_identifier) if link_visible),
          burn_path: build_path(:receipt, receipt.identifier, 'burn'),
          metadata_path: build_path(:receipt, receipt.identifier), # maintain public API
          share_url: (build_url(domain_uri, build_path(:secret, receipt.secret_identifier)) if link_visible),
          metadata_url: build_url(domain_uri, build_path(:receipt, receipt.identifier)), # maintain public API
          burn_url: build_url(domain_uri, build_path(:receipt, receipt.identifier, 'burn')),
        })

        {
          success: greenlighted,
          record: attributes,
          details: {
            type: 'record',
            title: "Secret burned",
            display_lines: 0,
            display_feedback: false,
            no_cache: true,
            view_count: 0,
            has_passphrase: false,
            can_decrypt: false,
            is_truncated: false,
            show_secret: false,
            show_secret_link: false,
            show_receipt_link: false, # maintain public API
            show_receipt: true,
            show_metadata: true, # maintain public API
            show_recipients: !receipt.recipients.to_s.empty?,
            is_orphaned: false,
          },
        }
      end

      private

      # Client IP for the per-secret+IP passphrase rate-limit tier (M-8). V1
      # logic is constructed with (sess, cust, params, locale) and has no
      # strategy_result / per-request IP plumbing, so this is nil today and the
      # limiter falls back to the global per-secret backstop. Kept as a single
      # seam so v1 can adopt the per-IP tier if an IP is ever threaded in.
      def passphrase_client_ip
        return unless respond_to?(:strategy_result)

        strategy_result&.metadata&.[](:ip)
      end

    end

  end
end
