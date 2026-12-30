# apps/api/v2/logic/secrets/base_secret_action.rb
#
# frozen_string_literal: true

require 'onetime/secret_lifetime_policy'
require 'onetime/logic/creation_sharing_policy'
require 'onetime/logic/passphrase_validation'
require 'onetime/security/conceal_secret_rate_limiter'
require_relative 'display_type_param'

module V2::Logic
  module Secrets
    using Familia::Refinements::TimeLiterals

    class BaseSecretAction < V2::Logic::Base
      include Onetime::Logic::CreationSharingPolicy
      include Onetime::Logic::PassphraseValidation

      include Onetime::LoggerMethods
      include Onetime::Security::ConcealSecretRateLimiter
      include DisplayTypeParam

      attr_reader :passphrase,
        :secret_value,
        :kind,
        :ttl,
        :recipient,
        :recipient_safe,
        :greenlighted,
        :receipt,
        :secret,
        :share_domain,
        :custom_domain,
        :payload
      attr_accessor :token

      # Process methods populate instance variables with the values. The
      # raise_concerns and process methods deal with the values in the instance
      # variables only (no more params access).
      def process_params
        # All parameters are passed in the :secret hash (secret[:ttl], etc)
        # Only an ABSENT secret (or JSON null) gets the empty default. `|| {}`
        # also swallowed an explicit `false`, which then passed the Hash check
        # and, on the generate endpoint, produced a default secret from a
        # payload that should have been rejected.
        @payload = params['secret']
        @payload = {} if @payload.nil?
        # Anything but a Hash (a String, but also an Array from `secret[]=x`
        # or a JSON scalar such as `false`) would raise TypeError/NoMethodError
        # out of the fetches below and surface as a 500. Reject it as a form error.
        raise_form_error 'Incorrect payload format' unless payload.is_a?(Hash)

        raise_form_error 'Incorrect payload format', field: :ttl unless scalar_param?(payload['ttl'])

        process_secret
        process_display_type
        process_passphrase
        process_recipient
        process_share_domain
      end

      # A payload field that may be coerced with to_i/to_s: absent, a String
      # (form or JSON string) or a finite Numeric (JSON number). Arrays and
      # Hashes from nested form keys are not, and neither is Infinity: to_i
      # raises on it. Middleware::JsonNumberRange refuses such a number in a
      # body declared as application/json. Otto parses a body with a similar
      # type by itself, so this check is needed too.
      def scalar_param?(value)
        value.nil? || value.is_a?(String) || (value.is_a?(Numeric) && value.finite?)
      end

      def raise_concerns
        # Throughput cap on anonymous secret creation (finding F-02). Charged
        # ONLY to guests — an authenticated caller is accountable through their
        # Customer record and plan limits and is the legitimate high-volume
        # creator — and enforced ahead of the Receipt.spawn_pair write in
        # #process, so a throttled flood reaches no datastore growth. Keyed on
        # the edge-masked client IP the auth strategy resolved. Raises
        # Onetime::LimitExceeded, rendered as the ADR-013 429 (otto_hooks.rb).
        # The V1 controller enforces the same limiter over the same subject; keep
        # them in lockstep. See Onetime::Security::ConcealSecretRateLimiter.
        enforce_conceal_secret_rate_limit!(conceal_secret_client_ip) if anonymous_user?

        require_entitlement!('api_access')
        raise_form_error 'Unknown type of secret' if kind.nil?

        validate_sharing_controls
        validate_display_type
      end

      def process
        validate_sharing_controls unless @sharing_controls_checked
        create_secret_pair
        handle_success
      end

      def success_data
        {
          success: greenlighted,
          record: {
            receipt: receipt.safe_dump,
            metadata: receipt.safe_dump, # V2 backward-compat alias
            secret: secret.safe_dump,
            share_domain: share_domain, # we return the value, but don't save it
          },
          details: {
            kind: kind,
            recipient: recipient,
            recipient_safe: recipient_safe,
          },
        }
      end

      def form_fields
        {
          share_domain: share_domain,
          secret: secret_value,
          recipient: recipient,
          ttl: ttl,
          kind: kind,
          display_type: display_type,
        }
      end

      def redirect_uri
        ['/receipt/', receipt.identifier].join
      end

      protected

      def process_ttl(policy = Onetime::SecretSharingPolicy.new)
        @ttl = payload.fetch('ttl', nil)

        # Get configuration options. OT::Config.after_load guarantees both
        # (Config::DEFAULTS); the fallbacks cover a config built without it.
        default_ttl = OT.conf.get('site.secret_options.default_ttl', 7.days)
        ttl_options = OT.conf.get('site.secret_options.ttl_options', [1.minute, 1.hour, 1.day, 7.days])

        # Limit enforcement: fail-open (unlimited) when no billing, else plan limit.
        config_max = ttl_options.max || 30.days
        max_ttl    = if auth_org && auth_org.respond_to?(:limit_for)
                    org_limit = auth_org.limit_for('secret_lifetime')
                    org_limit.positive? ? org_limit : config_max
                  elsif anonymous_user?
                    anonymous_max_ttl(config_max)
                  else
                    config_max
                  end

        # Apply default if nil
        @ttl       = default_ttl || 7.days if ttl.nil?

        # Convert to integer, now that we know it has a value
        @ttl = [ttl.to_i, policy.configured_max_ttl].compact.min

        # Entitlement gate: requests beyond free tier TTL require extended_default_expiration.
        # This runs before clamping so the user gets a clear error with upgrade path
        # instead of a silent clamp.
        free_ttl = free_tier_ttl_ceiling
        if ttl > free_ttl && auth_org && !auth_org.can?('extended_default_expiration')
          require_entitlement!('extended_default_expiration')
        end

        @ttl = policy.clamp_ttl(ttl, ceiling: max_ttl)
      end

      # The authenticated free-tier TTL ceiling (14 days).
      #
      # Sole consumer is the loud entitlement gate in process_ttl. The anonymous
      # path does NOT derive from this — it has its own configured ceiling (see
      # anonymous_max_ttl), which on a billing-enabled deployment is additionally
      # bounded by the free-tier limit.
      #
      # @return [Integer] Free-tier TTL ceiling in seconds
      def free_tier_ttl_ceiling
        Onetime::Models::Features::WithEntitlements::DEFAULT_FREE_TTL
      end

      def process_secret
        raise NotImplementedError, 'You must implement process_secret'
      end

      # Our passphrase contract: presence determines intent.
      #   - Param key missing → no passphrase protection (nil)
      #   - Param key present → use value as-is (including empty string)
      #
      # We honour exactly what is included with the request without guessing.
      # It's the, "if it fits, I sits" design model.
      #
      # UX concerns (e.g. preventing accidental empty-passphrase secrets) are
      # the client's responsibility. The API layer remains value-neutral.
      def process_passphrase
        unless scalar_param?(payload['passphrase'])
          raise_form_error 'Incorrect payload format', field: :passphrase
        end
        @passphrase = payload.key?('passphrase') ? payload['passphrase'].to_s : nil
      end

      # Upper bound on recipient candidates examined. The contract keeps only
      # the first non-empty address (see #process_recipient), so a longer list
      # contributes nothing more.
      MAX_RECIPIENT_CANDIDATES = 10

      # Our recipient contract: a list holding at most one sanitized string.
      # A legacy list contributes its first non-empty sanitized address; the
      # rest are ignored, so validation, the receipt and delivery agree.
      #
      # Sanitization keeps trash out but does not validate as an email address.
      #
      def process_recipient
        # Collect recipient candidates incrementally, descending into nested
        # `recipient[]` arrays and stopping at the first usable address or once
        # MAX_RECIPIENT_CANDIDATES have been examined, so a large list is never
        # copied or fully parsed. Reject rather than silently drop when the cap
        # is reached before a usable address is found.
        @recipient          = []
        @recipient_examined = 0
        @recipient_overflow = false
        catch(:recipient_done) { scan_recipient_candidate(payload['recipient']) }
        if @recipient.empty? && @recipient_overflow
          raise_form_error 'Too many recipient addresses', field: 'recipient', error_type: 'invalid_email'
        end
        @recipient_safe     = recipient.collect { |r| OT::Utils.obscure_email(r) }
      end

      # Depth-first, bounded walk for #process_recipient. Throws :recipient_done
      # as soon as a usable address is found or the candidate cap is exceeded, so
      # neither the list nor its nesting is traversed or copied in full.
      def scan_recipient_candidate(value)
        return value.each { |child| scan_recipient_candidate(child) } if value.is_a?(Array)
        return if value.nil?

        if @recipient_examined >= MAX_RECIPIENT_CANDIDATES
          @recipient_overflow = true
          throw :recipient_done
        end
        @recipient_examined += 1

        sanitized = sanitize_email(value, on_error: nil)
        raise_form_error 'Invalid email address', field: 'recipient', error_type: 'invalid_email' if sanitized.nil?
        return if sanitized.empty?

        @recipient = [sanitized]
        throw :recipient_done
      end

      # Capture the selected domain the link is meant for, as long as it's
      # a valid public domain (no pub intended). This is the same validation
      # that CustomDomain objects go through so if we don't get past this
      # most basic of checks, then whatever this is never had a whisker's
      # chance in a lion's den of being a custom domain anyway.
      #
      # This records the *requested* domain only. Whether an anonymous request
      # is allowed to use it is decided later in validate_anonymous_share_domain
      # (display_domain is not reliably available this early across API versions).
      def process_share_domain
        potential_domain = sanitize_plain_text(payload['share_domain'].to_s)
        return if potential_domain.empty?

        unless Onetime::CustomDomain.valid?(potential_domain)
          secret_logger.info 'Invalid share domain',
            { domain: potential_domain, action: 'validate_share_domain', result: :invalid }
          return
        end

        # If the given domain is the same as the site's host domain, then
        # we simply skip the share domain stuff altogether.
        if Onetime::CustomDomain.default_domain?(potential_domain)
          secret_logger.info 'Ignoring default share domain',
            {
              domain: potential_domain,
              action: 'validate_share_domain',
              result: :default_domain_skipped,
            }
          return
        end

        # Otherewise, it's good to go.
        @share_domain = potential_domain
      end

      # Check each individual recipient email address using
      # the centralized Truemail-based validation. Depending
      # on the configuration, this could be a regex, mx, or
      # full smtp level check.
      def validate_recipient
        return if recipient.empty?

        if anonymous_user?
          # Account-required is an authentication failure, not a field
          # validation problem: Onetime::Unauthorized maps to 401 at the Otto
          # edge (otto_hooks.rb), where FormError's blanket handler would
          # return a misleading 422. (2026-07-29 API audit, item 2. V1 is
          # intentionally unchanged: its legacy contract collapses both
          # classes to 404, so no status bug exists there.)
          raise Onetime::Unauthorized, 'An account is required to send emails.'
        end

        validate_recipient_policy
        recipient.each do |email_address|
          next if valid_email?(email_address)

          raise_form_error "Undeliverable email address: #{email_address}",
            field: 'recipient',
            error_type: 'invalid_email'
        end
      end

      # Validates the share domain for secret creation.
      # Determines appropriate domain and validates access permissions.
      def validate_share_domain
        validate_anonymous_share_domain
        @share_domain = determine_share_domain
        validate_domain_access(@share_domain)
      end

      # Guest share-domain policy (issue #3311): a guest's link is always created
      # on the domain they are currently visiting. The POST body can only reject
      # the request (by naming a *different* custom domain); it can never redirect
      # the link to another tenant's domain. The single exception is the operator
      # link pool (#4063), which is not a tenant domain at all — see below.
      #
      #   Guest is on…    | POST body share_domain          | Result
      #   ----------------+---------------------------------+--------------------------
      #   custom domain X | X, omitted, canonical, or junk  | allowed — link on X
      #   custom domain X | a different valid custom dom. Y | rejected (Forbidden)
      #   custom domain X | a link-pool member (#4063)      | allowed — link still on X
      #   canonical       | omitted, canonical, or junk     | allowed — link on canonical
      #   canonical       | a link-pool member (#4063)      | allowed — link on that pool
      #                   |                                 |   host, not on canonical
      #   canonical       | any other valid custom domain   | rejected (Forbidden)
      #
      # Nuance: only a valid, non-default custom domain that differs from the one
      # the guest is on counts as a smuggle. process_share_domain already filters
      # empty, malformed, and canonical/default values to nil, so they arrive here
      # as "no request" (share_domain.nil?) and are ignored rather than rejected —
      # the link is created on whatever domain the guest is on. The only legitimate
      # non-nil values are the Host-header custom domain (display_domain), i.e. a
      # guest using the /guest endpoints on a branded domain, and a link-pool host.
      #
      # Link-pool exemption (#4063) — why this does NOT reopen #3311. That rule
      # (commit 18fa96e431) protects tenant-branded CustomDomain records: brand,
      # logo, signin config, i.e. a phishing surface a guest could aim a link at.
      # A LINK_DOMAINS member is categorically not that. It is an operator-blessed
      # member of the canonical host set with NO CustomDomain record by design
      # (see link_pool_host?), an exact canonical match outranks :custom in the
      # Chooserator, and ConfigureDomains warns the operator at boot if they list
      # a host that IS registered. The exemption grants guests exactly the
      # treatment the canonical host already gets, on a host the deployment
      # serves itself.
      #
      # The guard is required, not merely tidy: this method runs BEFORE
      # validate_domain_access, so that method's pool admission is unreachable
      # for guests without it and every anonymous POST naming a pool member 403s.
      # process_share_domain only nils out ANCHOR hosts, so a non-anchor pool
      # member survives as a non-nil @share_domain — which is exactly what the
      # homepage form posts once it falls back to the pool instead of canonical
      # (the canonical-excluded case in #4063).
      #
      # DECIDED, do not "fix" this either way: a guest may name ANY pool member,
      # not just the operator's first entry. Every pool entry is operator-blessed
      # and equivalent, so free choice is the intended product behavior.
      #
      # On a branded host the exemption is inert: determine_share_domain still
      # pins guests to the Host header, so the link lands on the branded domain
      # regardless of which pool member was named.
      #
      # Authenticated callers are unaffected: domain selection is governed by
      # validate_domain_permissions (ownership / membership).
      #
      # Keep textually parallel with the V1 implementation
      # (apps/api/v1/logic/secrets/base_secret_action.rb).
      def validate_anonymous_share_domain
        return unless anonymous_user?
        return if share_domain.nil?
        return if link_pool_host?(share_domain)
        return if custom_domain? && share_domain.casecmp?(display_domain.to_s)

        secret_logger.warn 'Anonymous cross-domain share_domain rejected',
          {
            domain: share_domain,
            display_domain: display_domain,
            action: 'validate_anonymous_share_domain',
            result: :cross_domain,
          }
        raise Onetime::Forbidden.new(
          "You do not have permission to use domain: #{share_domain}",
          error_key: 'api.secrets.errors.domain_permission_anonymous_cross_domain',
          args: { domain: share_domain },
        )
      end

      # @sync src/schemas/contracts/config/public.ts — passphrase options
      def validate_passphrase
        # Check if passphrase is required
        if (@sharing_policy || Onetime::SecretSharingPolicy.new).passphrase_required? && passphrase.to_s.match?(/\A[[:space:]]*\z/)
          raise_form_error 'A passphrase is required for all secrets',
            field: 'passphrase',
            error_key: 'api.secrets.errors.passphrase_required'
        end

        validate_provided_passphrase
      end

      private

      # Edge-masked client IP for the creation limiter, read from the same
      # StrategyResult metadata the passphrase limiter uses in these files
      # (burn/reveal/show_secret#passphrase_client_ip). Guarded with respond_to?
      # because a direct/spec construction may build the logic without a
      # strategy_result; AuthStrategies::Helpers#client_ip sources it from
      # env['otto.client_ip'], so the key is trusted-proxy-resolved and not
      # header-spoofable. nil (no client IP) is charged to the shared
      # no-client-ip bucket (see conceal_secret_ip_keys).
      def conceal_secret_client_ip
        return unless respond_to?(:strategy_result)

        strategy_result&.metadata&.[](:ip)
      end

      def create_secret_pair
        # Load the scope records before the commit opens: reads inside
        # spawn_pair's transaction return futures, not values.
        # Resolved once and kept: record_created_activity runs after the
        # commit and must not repeat the load, whose failure would then fail
        # a creation that has already been stored.
        @receipt_org  = receipt_organization
        org           = @receipt_org
        domain_record = receipt_custom_domain

        @receipt, @secret = Onetime::Receipt.spawn_pair(
          cust&.objid,
          ttl,
          secret_value,
          passphrase:,
          domain: share_domain,
          kind:,
          display_type:,
          org_id: org&.objid,
          domain_id: domain_record&.objid,
          domain_org_id: domain_record&.org_id,
        ) do |pending_receipt|
          index_receipt(pending_receipt, org, domain_record)
        end

        # spawn_pair returns only a pair whose commit EXEC confirmed; it raises
        # Onetime::SecretCreationFailed otherwise.
        @greenlighted = true
      end

      def handle_success
        return raise_form_error 'Could not store your secret' unless greenlighted

        update_stats
        record_created_activity
        send_email_to_recipient

        success_data
      end

      # Required registrations, queued inside the spawn_pair commit so the
      # pair never exists without them. The domain index applies to guests
      # too, so domain owners see activity on their branded links; the
      # owner's receipt list and the organization index (org-scoped receipt
      # queries via org.receipts) apply to authenticated creators.
      def index_receipt(pending_receipt, org, domain_record)
        pending_receipt.add_to_custom_domain_receipts(domain_record) if domain_record
        return if anonymous_user?

        cust.add_receipt pending_receipt
        pending_receipt.add_to_organization_receipts(org) if org
      end

      # The organization the receipt is stamped with (org_id) and whose
      # Secret Activity trail records its events: the authenticated creator's
      # current context (auth_org, from OrganizationContext), or for a guest
      # the organization that owns the custom domain the secret is shared on.
      # A guest on the canonical host or a link-pool host has none.
      #
      # A guest receipt is stamped for the trail only: index_receipt still
      # keeps it out of the organization's receipt index.
      def receipt_organization
        return guest_receipt_organization if anonymous_user?

        auth_org
      end

      # The organization owning the custom domain a guest shares on, or nil.
      # An archived organization can still own its domains
      # (Organization#archive! leaves them attached), so it is skipped here
      # as OrganizationLoader skips it for members.
      def guest_receipt_organization
        org = receipt_custom_domain&.primary_organization
        org unless org.nil? || org.archived?
      end

      # The registered custom domain the secret is shared on, or nil for the
      # canonical host or a domain without a CustomDomain record.
      def receipt_custom_domain
        @selected_sharing_domain
      end

      # Optional follow-ups run after the commit. Each failure is logged by
      # creation_followup and never fails a creation that already committed.
      def update_stats
        unless anonymous_user?
          Onetime::Receipt.creation_followup(:customer_stats, receipt) do
            cust.increment_field :secrets_created
          end
        end

        Onetime::Receipt.creation_followup(:global_stats, receipt) do
          Onetime::Customer.secrets_created.increment
        end
      end

      # The organization audit trail's 'created' event, best-effort by design
      # (see Receipt#record_org_secret_activity_event). An authenticated
      # creator records actor=creator with the FULL objid: unique
      # traceability (AU-3 / PCI 10.2.2), resolved to an identity at read
      # time (#3637). A guest on a custom domain records actor=anonymous and
      # no actor_id.
      def record_created_activity
        org = @receipt_org
        return unless org

        actor_attrs = if anonymous_user?
                        { 'actor' => 'anonymous' }
                      else
                        { 'actor' => 'creator', 'actor_id' => cust.objid }
                      end

        Onetime::Receipt.creation_followup(:created_activity, receipt) do
          receipt.record_org_secret_activity_event('created', organization: org, **actor_attrs)
        end
      end

      def send_email_to_recipient
        return if recipient.nil? || recipient.empty?

        Onetime::Receipt.creation_followup(:recipient_email, receipt) do
          receipt.deliver_by_email cust, locale, secret, recipient.first
        end
      end

      # Determines which domain should be used for sharing.
      #
      # share_domain is the authenticated Domain Context selection. Guest requests
      # are validated upstream by validate_anonymous_share_domain (issue #3311),
      # which rejects any anonymous attempt to use a domain other than the Host
      # header. The anonymous_user? check here is a defensive second layer: a
      # guest on a custom domain is always resolved to that Host domain regardless
      # of @share_domain. Authenticated users keep their explicit selection,
      # falling back to the Host-header domain on a custom domain with no override.
      #
      # @return [String, nil] The domain to use for sharing
      def determine_share_domain
        return display_domain if custom_domain? && anonymous_user?
        return share_domain if share_domain

        display_domain if custom_domain?
      end

      # Validates domain exists and checks access permissions.
      #
      # @param domain [String, nil] Domain to validate
      # @raise [FormError] If domain is invalid or access is not permitted
      def validate_domain_access(domain)
        return if domain.nil?

        # Operator link-pool hosts are admitted here, BEFORE the
        # CustomDomain lookup below rejects them (#4063). See
        # link_pool_host? for why they have no record to look up.
        return if link_pool_host?(domain)

        # e.g. dbkey -> customdomain:display_domain_index -> hash -> key: value
        # where key is the domain and value is the domainid
        domain_record = sharing_domain_record(domain)
        raise_form_error "Unknown domain: #{domain}" if domain_record.nil?

        # Resolve the anonymous-creation gate once and thread it into the
        # permission check below. Both this debug line and
        # validate_domain_permissions consult allow_public_secret_creation?, and
        # each call is an independent HomepageConfig read (one Redis HGETALL of
        # the same record) — two reads per anonymous custom-domain request
        # (#3631). Passing the resolved value down collapses that to one read
        # WITHOUT memoizing on the CustomDomain instance: an instance memo goes
        # stale after an in-request HomepageConfig write, which is why a prior
        # per-instance cache was reverted and the model predicate stays
        # read-through.
        #
        # ip_match is the request's env['otto.ip_match'] closure (via the
        # strategy metadata): a homepage with network rules admits anonymous
        # creation only from the ranges it allows, judged at full precision
        # against the unmasked client IP without exposing it. Domains without
        # rules ignore it.
        allow_public = domain_record.allow_public_secret_creation?(ip_match: ip_match)

        secret_logger.debug 'Validating domain access',
          {
            domain: domain,
            custom_domain: custom_domain?,
            allow_public: allow_public,
            accessible: domain_record.accessible_by?(@cust),
            user_id: @cust&.objid,
          }

        validate_domain_permissions(domain_record, allow_public)
        validate_domain_verification(domain_record)
        @selected_sharing_domain = domain_record
      end

      # Whether the requested domain is a member of the operator link pool
      # (features.domains.link_domains, #4063).
      #
      # A pool member is blessed by CONFIG, not by a CustomDomain
      # registration, and having NO CustomDomain row is the expected — in
      # fact the required — state for one. That is the whole point of
      # LINK_DOMAINS: an operator offers their own link hosts without
      # creating tenant domain records for them, and no tenant can attach
      # brand or signin configuration to one. Do NOT "fix" this by
      # requiring a record or by auto-creating one; without this admission
      # every host the domain-context picker offers 422s with
      # 'Unknown domain' at secret creation.
      #
      # There is no per-domain permission to check either: pool members are
      # canonical-set members (Utils::CanonicalHosts.hosts), i.e. hosts the
      # deployment serves itself, so ownership/membership does not apply.
      # If an operator lists a host that IS a registered CustomDomain, this
      # branch wins — matching DomainStrategy, where the exact canonical
      # match outranks :custom. ConfigureDomains warns about that config.
      #
      # Membership is answered by Middleware::DomainStrategy.link_pool_host?,
      # NOT by reading features.domains.link_domains out of config. The config
      # read skipped both of the middleware's gates — features.domains.enabled,
      # and membership in the parsed canonical set — so with domains disabled,
      # or with an entry that does not parse, this admitted hosts the
      # middleware classifies :invalid and the picker never offers. Admission
      # here and classification there must answer from the same set.
      #
      # Normalization mirrors CustomDomain.default_domain?: display_domain on
      # the input (which also rejects garbage, via the rescue below),
      # DomainParser on the resolved pool, so 'Short.Example.COM' matches a
      # pool entry of 'short.example.com'.
      #
      # Keep logically parallel with the V1 implementation (apps/api/v1/...);
      # logging differs because V1 has no structured secret_logger.
      #
      # @param domain [String] The requested share domain
      # @return [Boolean] true when the domain is an operator link-pool host
      def link_pool_host?(domain)
        input_display = Onetime::CustomDomain.display_domain(domain)

        Onetime::Middleware::DomainStrategy.link_pool_host?(input_display)
      rescue PublicSuffix::Error, Onetime::Problem => ex
        # Unparseable input is not a pool member. Fall through to the
        # CustomDomain lookup, which rejects it as an unknown domain.
        secret_logger.info 'Unparseable share domain for link pool check',
          { domain: domain, action: 'link_pool_host', result: :unparseable, error: ex.message }
        false
      end

      # Rejects secret creation against a custom share_domain that is not
      # served as a tenant domain (CustomDomain#served_as_tenant?, the same
      # answer DomainStrategy classifies the host by), whatever
      # features.domains.require_verified says. A link on such a domain would
      # open to a 404.
      #
      # features.domains.require_verified, when on, additionally requires the
      # verified flag, including under passthrough. Canonical domains are
      # filtered out earlier in process_share_domain via default_domain?.
      #
      # @param domain_record [CustomDomain] The domain record to check
      # @raise [FormError] If the domain is not served, or require_verified is
      #   on and the domain is not yet verified
      def validate_domain_verification(domain_record)
        served   = domain_record.served_as_tenant?
        required = OT.conf.get('features.domains.require_verified').to_s == 'true'
        return if served && (!required || domain_record.verified.to_s == 'true')

        secret_logger.warn 'Unverified custom share_domain rejected',
          {
            domain: share_domain,
            user_id: @cust&.objid,
            action: 'validate_domain_verification',
            result: :unverified,
          }
        raise_form_error "Custom domain is not verified: #{share_domain}",
          field: 'share_domain',
          error_type: 'domain_unverified'
      end

      def deny_authenticated_domain
        secret_logger.warn 'Member lacks access to sharing domain',
          {
            domain: share_domain,
            user_id: @cust&.objid,
            action: 'validate_domain_permissions',
            result: :non_owner,
          }
        raise Onetime::Forbidden.new(
          "You do not have permission to use domain: #{share_domain}",
          error_key: 'api.secrets.errors.domain_permission_authenticated_non_owner',
          args: { domain: share_domain },
        )
      end

      # Validates domain permissions based on context and configuration.
      #
      # @param domain_record [CustomDomain] The domain record to validate
      # @param allow_public [Boolean, nil] Pre-resolved
      #   domain_record.allow_public_secret_creation? from the caller, to avoid
      #   a second HomepageConfig read (#3631). nil means "not resolved yet" —
      #   the anonymous custom-domain branch computes it on demand, so direct
      #   callers (specs, other logic) may still pass just the record.
      # @raise [Onetime::Forbidden] If access is not permitted
      # @see docs/specs/domain-permissions/domain-permissions.md for the full truth table
      #
      # Validation Rules (issue #3073):
      # - Domain owner / org member: always permitted, regardless of toggle.
      # - Authenticated non-owner: never permitted. The Homepage Secrets toggle
      #   gates anonymous public intake; it does not let authenticated users
      #   borrow someone else's domain.
      # - Anonymous on a custom domain: gated by the Homepage Secrets toggle.
      # - Anonymous on the canonical domain (with share_domain set to a custom
      #   domain): not permitted.
      def validate_domain_permissions(domain_record, allow_public = nil)
        # Any org member can always use the domain.
        return if domain_record.accessible_by?(@cust)

        # Authenticated non-member: permission denied regardless of toggle.
        # The toggle controls anonymous traffic, not who may share via the
        # domain when authenticated.
        deny_authenticated_domain unless anonymous_user?

        # Anonymous on a custom domain: gated by the Homepage Secrets toggle
        # AND the homepage secrets_mode — a homepage presenting the incoming
        # form ('incoming' mode) is public but does not authorize anonymous
        # secret CREATION (visitors send secrets via the incoming API instead).
        if custom_domain?
          # Reuse the gate resolved by validate_domain_access when present;
          # recompute only for direct callers that pass just the record. `false`
          # is a valid pre-resolved value, so guard on nil, not falsiness.
          allow_public = domain_record.allow_public_secret_creation?(ip_match: ip_match) if allow_public.nil?
          return if allow_public

          secret_logger.warn 'Public sharing disabled for domain',
            {
              domain: share_domain,
              user_id: @cust&.objid,
              action: 'validate_domain_permissions',
              result: :access_denied,
            }
          raise Onetime::Forbidden.new(
            "Public sharing disabled for domain: #{share_domain}",
            error_key: 'api.secrets.errors.domain_public_sharing_disabled',
            args: { domain: share_domain },
          )
        end

        # Anonymous on canonical domain attempting to share via someone else's
        # custom domain via share_domain.
        secret_logger.warn 'Anonymous cross-domain access denied',
          {
            domain: share_domain,
            action: 'validate_domain_permissions',
            result: :non_owner,
          }
        raise Onetime::Forbidden.new(
          "You do not have permission to use domain: #{share_domain}",
          error_key: 'api.secrets.errors.domain_permission_anonymous_cross_domain',
          args: { domain: share_domain },
        )
      end
    end
  end
end
