# apps/api/colonel/logic/colonel/domain_detail_presenter.rb
#
# frozen_string_literal: true

require 'onetime/domain_validation/features'

module ColonelAPI
  module Logic
    module Colonel
      # Shared read-out for one custom domain on the colonel detail surfaces:
      # GetCustomDomain (the detail page) and SetDomainValidationStrategy
      # (which answers with the same record so the page refreshes in one
      # call). Read-only: nothing here writes or audits.
      module DomainDetailPresenter
        # Canonical name of the strategy that serves through Approximated, and
        # the one Caddy issues certificates for on demand.
        APPROXIMATED = 'approximated'
        CADDY        = 'caddy_on_demand'

        # `source` value CaddyOnDemandStrategy::VHOST_SOURCE puts on the status
        # blob it writes from its own probe. Approximated's payload has no
        # `source` key.
        PROBE_SOURCE = 'tls_probe'

        private

        # safe_dump omits verification_state / resolving / ready — merge them in,
        # typed to match VerifyCustomDomain / CreateCustomDomain so the frontend
        # shares one Zod schema across all three colonel domain responses.
        #
        # domain_id overrides safe_dump's own `domainid` (no underscore) key —
        # every other colonel domain response (VerifyCustomDomain, ListCustomDomains,
        # RepairDomain, TransferDomain) uses `domain_id`, and the frontend Zod
        # schema (colonelDomainDetailRecordSchema) requires it.
        #
        # The owner fields mirror the ListCustomDomains row, so a cold deep link
        # to the detail page still knows the owning org. The console links to
        # it by `org_extid`, never by the internal `org_id`.
        #
        # @param domain [Onetime::CustomDomain]
        # @return [Hash]
        def domain_detail_record(domain)
          org = domain.primary_organization
          domain.safe_dump.merge(
            domain_id: domain.domainid,
            verification_state: domain.verification_state.to_s,
            verified_by_override: domain.verified_by_override == true,
            resolving: domain.resolving.to_s == 'true',
            ready: domain.ready?,
            # With the raw error and issuers, for support. The owner's view
            # (safe_dump) has the reason category only.
            certificate_issuance_failure: domain.certificate_issuance_failure(detail: true),
            org_id: domain.org_id,
            org_extid: org&.extid,
            org_name: org&.display_name,
          )
        end

        # How this domain is validated and where each step stands, for the
        # admin "Validation" section. Every strategy fact is the one in
        # effect for this domain (its own override, else the install's), so
        # the steps describe the edge that actually serves it.
        #
        # Times are epoch seconds (Integer) or nil.
        #
        # @param domain [Onetime::CustomDomain]
        # @return [Hash] { strategy:, ownership:, routing:, certificate: }
        def domain_validation_status(domain)
          effective = validation_features.effective_strategy_name_for(domain)
          {
            strategy: validation_strategy_status(domain, effective),
            ownership: validation_ownership_status(domain),
            routing: validation_routing_status(domain),
            certificate: validation_certificate_status(domain, effective),
          }
        end

        def validation_features
          Onetime::DomainValidation::Features
        end

        # stored is the raw field (capped, it is operator-set but still free
        # text in the datastore). stored_ignored flags a stored value the
        # install does not honor: an unknown name, passthrough, or any value
        # on an install whose own strategy does not allow overrides.
        def validation_strategy_status(domain, effective)
          features = validation_features
          override = features.override_strategy_name(domain)
          stored   = domain.validation_strategy.to_s.strip
          stored   = stored.empty? ? nil : stored[0, 64]

          {
            effective: effective,
            source: override ? 'domain' : 'install',
            override: override,
            stored: stored,
            stored_ignored: !stored.nil? && override.nil?,
            install: features.effective_strategy_name,
            install_allows_override: features.install_allows_override?,
            choices: features::OVERRIDABLE_STRATEGIES,
          }
        end

        # txt_pass_at: the last passing TXT check (verified_confirmed_at),
        # nil when none is on record. unconfirmed_since: the first
        # indeterminate check since that pass, nil when none. It starts
        # VerifyDomain::ConfirmationWindow: an indeterminate check more than
        # MAX_AGE later withdraws ownership_verified. Never set for a domain
        # held by an operator override.
        def validation_ownership_status(domain)
          {
            verified: domain.ownership_verified == true,
            by_override: domain.verified_by_override == true,
            txt_pass_at: domain.txt_pass_recorded? ? domain.verified_confirmed_at.to_i : nil,
            unconfirmed_since: epoch_or_nil(domain.verified_unconfirmed_since),
          }
        end

        # The edge status (vhost) is the report of whichever strategy last
        # checked the domain: Approximated's, or Caddy on-demand's TLS probe
        # (CaddyOnDemandStrategy writes the same `status` values). VerifyDomain
        # stores it, and sets vhost_fetch_failed_at, for whichever strategy
        # ran. vhost_source names that strategy, so the page can tell a status
        # observed under the strategy in effect from one left by an earlier
        # strategy (nil when no status is stored).
        def validation_routing_status(domain)
          vhost  = parsed_vhost(domain)
          status = text_or_nil(vhost['status'])
          {
            resolving: domain.resolving.to_s == 'true',
            vhost_status: status,
            vhost_status_message: text_or_nil(vhost['status_message']),
            vhost_source: status ? vhost_source_name(vhost) : nil,
            vhost_fetch_failed_at: epoch_or_nil(domain.vhost_fetch_failed_at),
          }
        end

        # has_ssl is the certificate observation in the stored edge status:
        # true or false as the last check that learned it reported, nil when
        # no stored status says (never checked, passthrough, or a check that
        # could not tell and had nothing to carry). ready is the domain's
        # lifecycle state (ownership accepted and resolving): a ready domain
        # can still have no certificate, so the page reads has_ssl.
        #
        # certificate_obtained_since_probe mirrors the customer GetDomain
        # read: only meaningful under caddy_on_demand, nil otherwise.
        def validation_certificate_status(domain, effective)
          obtained = effective == CADDY ? domain.certificate_obtained_since_probe? : nil
          {
            ready: domain.ready?,
            has_ssl: observed_has_ssl(parsed_vhost(domain)),
            certificate_obtained_since_probe: obtained,
          }
        end

        def observed_has_ssl(vhost)
          value = vhost['has_ssl']
          [true, false].include?(value) ? value : nil
        end

        def parsed_vhost(domain)
          data = domain.parse_vhost
          data.is_a?(Hash) ? data : {}
        end

        def vhost_source_name(vhost)
          vhost['source'] == PROBE_SOURCE ? CADDY : APPROXIMATED
        end

        def text_or_nil(value)
          text = value.to_s.strip
          text.empty? ? nil : text[0, 200]
        end

        def epoch_or_nil(value)
          number = value.to_i
          number.positive? ? number : nil
        end
      end
    end
  end
end
