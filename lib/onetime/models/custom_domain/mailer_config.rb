# lib/onetime/models/custom_domain/mailer_config.rb
#
# frozen_string_literal: true

require_relative '../features/boolean_encoding'
require_relative '../features/guarded_config_writes'
require_relative '../../mail/provider_registry'
require_relative 'sender_domain_proof'

#
# CustomDomain::MailerConfig - Per-domain mail sender configuration
#
# This model stores mail sender credentials bound to a specific CustomDomain.
# This enables per-domain email configuration where different domains owned
# by the same organization can use different mail providers and sender
# identities.
#
# Use Cases:
#   - Brand consistency: secrets.acme.eu sends from noreply@acme.eu, secrets.acme.com from noreply@acme.com
#   - Provider isolation: one domain uses SES, another uses SendGrid
#   - Compliance: regional domains use region-specific mail infrastructure
#
# Credential Binding:
#   The api_key is encrypted with AAD (Additional Authenticated Data) bound
#   to domain_id, preventing credential swapping attacks between domains.
#
# Verification Semantics:
#   - Changing from_address resets verified_at (DNS verification no longer applies)
#   - Changing api_key, from_name, or reply_to does NOT reset verified_at
#   - A verified sender stays verified while it is checked again, and when
#     that check ends without an answer. Only a definite no demotes it
#     (derive_verification_status). verification_status itself is the last
#     known good state, so every reader of it agrees.
#   - A sender becomes verified only once its organization has proven the
#     sender domain with a TXT record of its own (SenderDomainProof)
#
# DNS Data Storage (two-field design):
#   - provider_dns_data (jsonkey): Raw provider response hash, shape varies by provider.
#     Preserved for re-normalization and provider-specific operations.
#   - dns_records (jsonkey): Normalized Array of record hashes for UI display,
#     each with :type, :name, :value keys. Populated during provisioning.
#
class Onetime::CustomDomain::MailerConfig < Familia::Horreum
  include Familia::Features::Autoloader
  include Onetime::CustomDomain::SenderDomainProof

  # Supported mail provider types, derived from the authoritative
  # Onetime::Mail::ProviderRegistry. Historical ordering (smtp first)
  # is preserved for stable display/serialization; the registry itself
  # is ordered for auto-detection precedence.
  # See lib/onetime/mail/mailer.rb for provider implementations.
  PROVIDER_TYPES = (%w[smtp] + (Onetime::Mail::ProviderRegistry.providers - %w[smtp])).freeze

  # Other check errors can contain raw resolver exception messages.
  PUBLIC_DNS_ERRORS = %w[timeout ambiguous_record_set].freeze

  prefix :custom_domain__mailer_config

  feature :encrypted_fields

  # domain_id is the CustomDomain's identifier (objid), used as our key.
  # This creates a 1:1 relationship: one mailer config per domain.
  identifier_field :domain_id
  field :domain_id

  # Provider selection
  field :provider         # One of PROVIDER_TYPES

  # Sender identity fields
  field :from_name        # Display name for sender
  field :from_address     # Sender email address
  field :reply_to         # Reply-to address

  # DNS verification state (stored, updated by workers when both jobs complete)
  # Values: 'pending' | 'verified' | 'failed'
  # Updated by: DomainValidationWorker (after both jobs finish)
  field :verification_status
  field :verified_at          # Timestamp, cleared when from_address changes

  # Job lifecycle status fields (track WHERE the job is, not the outcome)
  # Values: queued, processing, completed, failed
  # See: lib/onetime/jobs/workers/job_lifecycle.rb
  field :dns_check_status       # DnsRecordCheckWorker lifecycle
  field :provider_check_status  # DomainValidationWorker lifecycle

  # Mark of the check request each status belongs to. ValidateSenderConfig
  # writes a new one with every request and puts it in the queue messages,
  # so a worker can tell a message of an earlier request from the current
  # one (Jobs::Workers::SenderCheckRequest). One per check: the rollback of
  # a request whose messages could not both be queued clears the mark of
  # each check it restores. Also empty on a record last checked by a
  # release that wrote no mark.
  field :dns_check_request_id
  field :provider_check_request_id

  # Verification outcome fields (track WHAT the result was)
  # nil = pending/unknown, true = passed, false = failed
  # These are set by workers after check completes
  field :dns_verified           # All DNS records have value_matches=true
  field :provider_verified      # Provider API confirms domain is verified

  # The value of the organization's TXT record on the sender domain, as the
  # last DNS check found it; SenderDomainProof::MISSING when it was not there.
  # Blank when no check has asked for it.
  field :sender_domain_proof

  # Sending mode: 'platform' (OTS manages DNS via provider API) or
  # future modes like 'byodns' (customer manages DNS manually).
  # Currently only 'platform' is supported.
  field :sending_mode

  # Provider-specific DNS/identity data returned from provider APIs.
  # Shape varies by provider:
  #   SES: { dkim_tokens: [...], region: "us-east-1", identity_arn: "..." }
  #   SendGrid: { subdomain: "em1234", dns_records: [...] }
  jsonkey :provider_dns_data

  # Normalized DNS records for UI display.
  # Uniform array format: [{ type: 'CNAME', name: '...', value: '...' }, ...]
  # Populated during provisioning from provider-specific dns_records.
  jsonkey :dns_records

  # Encrypted credential storage with domain-bound AAD
  encrypted_field :api_key, aad_fields: [:domain_id]

  # General state
  field :enabled          # Boolean string ('true'/'false')

  # Per-record DNS check results from DnsRecordCheckWorker.
  # Array of hashes: [{type:, name:, value:, dns_exists:, value_matches:, error:}, ...]
  # Pure fact-finding data — no pass/fail judgement.
  jsonkey :dns_check_results

  # Timestamps for dual verification completion tracking.
  # Cleared when re-validate is triggered; set by respective workers.
  field :dns_check_completed_at       # Unix timestamp, set by DnsRecordCheckWorker
  field :provider_check_completed_at  # Unix timestamp, set by DomainValidationWorker

  # Verification tracking fields (for caching and metrics)
  field :last_check_at      # Unix timestamp of last verification attempt
  field :check_duration_ms  # Duration of last check in milliseconds
  field :check_count        # Total number of verification attempts
  field :last_error         # Last error message if verification failed

  # Timestamps (Unix epoch integers)
  field :created
  field :updated

  # Field encoding spec consumed by the boolean_encoding feature (below)
  # and the registry's load-time setter check. Mailer is not
  # colonel-editable (ConfigRegistry KINDS `editable: false`), so this
  # does not enter the registry's composed FIELD_SPECS (#3951). The
  # TRI-STATE worker-written outcome fields (dns_verified /
  # provider_verified: nil = unknown) are deliberately excluded — they
  # keep parse_boolean_field's nil-preserving semantics.
  FIELD_SPECS = {
    'enabled' => { type: :boolean, storage: :string },
  }.freeze

  # Tolerant predicate + normalizing setter for `enabled` per the spec
  # above (#3951). Must come after both the field declaration and the
  # constant.
  feature :boolean_encoding
  feature :guarded_config_writes

  def init
    self.enabled             ||= 'false'
    self.verification_status ||= 'pending'
    self.sending_mode        ||= 'platform'
    # Job lifecycle fields default to nil (no job enqueued yet)
    # Outcome fields default to nil (unknown/pending)
  end

  # Check if the sender address has been verified via DNS.
  #
  # @return [Boolean] true if verification_status is 'verified'
  def verified?
    verification_status == 'verified'
  end

  # Whether the sender is verified by an earlier check and the last one
  # ended without an answer: a nameserver or the provider did not answer,
  # or a check did not finish. The sender stays in use; the page says that
  # the check could not be completed.
  #
  # @return [Boolean]
  def last_check_inconclusive?
    verified? && jobs_completed? && computed_verification_status != 'verified'
  end

  # Compute the verification status the two checks give by themselves,
  # whatever the config read before them. derive_verification_status decides
  # what is stored.
  #
  # Logic:
  #   - If either job is still active (queued/processing): 'pending'
  #   - If both outcomes are true and both jobs completed: 'verified'
  #   - If either outcome is false: 'failed'
  #   - If both jobs are terminal otherwise: 'failed' (an unknown outcome,
  #     or a failed job, is not a pass)
  #   - Default: 'pending'
  #
  # 'verified' needs both jobs COMPLETED, not only two true outcomes. An
  # outcome field keeps what the last finished check stored, and a later
  # run can end without writing one (the worker crashed, or its message
  # was rejected), leaving that value beside a FAILED status. It is then
  # not this check's result and does not count as a pass.
  #
  # @return [String] 'pending', 'verified', or 'failed'
  def computed_verification_status
    require_relative '../../jobs/workers/job_lifecycle'
    lifecycle = Onetime::Jobs::Workers::JobLifecycle

    # If either job is still in progress, we're pending
    return 'pending' if lifecycle.active?(dns_check_status)
    return 'pending' if lifecycle.active?(provider_check_status)

    # If we have outcome data, use it
    dns_ok         = parse_boolean_field(dns_verified)
    provider_ok    = parse_boolean_field(provider_verified)
    both_completed = [dns_check_status, provider_check_status].all?(lifecycle::COMPLETED)

    # Both must pass, in checks that completed, for verified status
    if dns_ok == true && provider_ok == true && both_completed
      'verified'
    elsif dns_ok == false || provider_ok == false ||
          (lifecycle.terminal?(dns_check_status) && lifecycle.terminal?(provider_check_status))
      'failed'
    else
      'pending'
    end
  end

  # Check if both verification jobs have completed (regardless of outcome).
  #
  # @return [Boolean] true if both dns_check_status and provider_check_status are terminal
  def jobs_completed?
    require_relative '../../jobs/workers/job_lifecycle'
    lifecycle = Onetime::Jobs::Workers::JobLifecycle

    lifecycle.terminal?(dns_check_status) && lifecycle.terminal?(provider_check_status)
  end

  # Check if any verification job is still in progress.
  #
  # @return [Boolean] true if either job is queued or processing
  def jobs_in_progress?
    require_relative '../../jobs/workers/job_lifecycle'
    lifecycle = Onetime::Jobs::Workers::JobLifecycle

    lifecycle.active?(dns_check_status) || lifecycle.active?(provider_check_status)
  end

  # Sets verification_status from the two outcome fields. Assignment only:
  # the job's guarded write (MailerConfig.record_job_result!) persists it
  # with the job's own fields, so the job that finishes second always sees
  # the other's result. Call it in every write that closes a check or
  # changes an outcome.
  #
  # A verified config keeps its status until a check gives a definite no (an
  # outcome of false). It is demoted in the write that stores that no, also
  # while the other job is active: left for later, a second run of the same
  # check that got no answer would replace the no. An unknown outcome (nil)
  # or a job that failed says nothing about the sender. Changing the sender
  # address resets the status, so 'verified' here is always for the current
  # address.
  #
  # Any other config gets the status the two checks give, once both jobs
  # are terminal. An unknown outcome does not verify it. Nor do two passes
  # while the organization has not proven the sender domain
  # (SenderDomainProof): the provider's records are the same for everybody who
  # names that domain. Decided here, on the stored record, so a check that
  # started when no proof was needed cannot verify a sender that needs one now.
  #
  # @param refuted [Boolean] whether the check found a definite no that
  #   neither outcome carries (CheckProviderVerification). A verified config
  #   then gets the status the two checks give: it stays verified only when
  #   both passed.
  # @return [String, nil] the status, nil while a job is active
  def derive_verification_status(refuted: false)
    completed = jobs_completed?
    refuted ||= [dns_verified, provider_verified].any? { |outcome| parse_boolean_field(outcome) == false }

    self.verification_status = permitted_verification_status(computed_verification_status) if verified? ? refuted : completed
    verification_status if completed
  end

  # The status a check result may put on this config: 'verified' only for a
  # config that has it already or whose sender domain is proven, else
  # 'failed'. Any other status is returned as it is.
  #
  # @param status [String]
  # @return [String]
  def permitted_verification_status(status)
    return status if status != 'verified' || verified? || sender_domain_proven?

    'failed'
  end

  # Update verification_status from the stored outcome fields and persist
  # it (through record_job_result!, so from the record as stored now), under
  # the rule of derive_verification_status.
  #
  # @return [String, nil] the new verification_status value; nil when the
  #   record is gone or sends from another address
  def update_verification_status!
    _, status = self.class.record_job_result!(domain_id, from_address) do |stored|
      stored.derive_verification_status
      stored.updated = Familia.now.to_i
      stored.verification_status
    end
    adopt_stored_values!(verification_status: status) if status
    status
  end

  # Parse a boolean field that may be stored as string, boolean, or nil.
  #
  # Public: the nil-preserving semantics are part of the tri-state
  # contract for the worker-written outcome fields (dns_verified /
  # provider_verified, nil = unknown). Serializers (e.g. ConfigRegistry's
  # colonel drift view) must use this rather than a `.to_s == 'true'`
  # coercion, which would render "unknown" as an authoritative false.
  #
  # Not OT::Utils.explicit_yes? for the same reason: it is a two-state
  # recognizer and would collapse nil into false. The stored values are
  # written by the worker as 'true' / 'false', so the wider operator-input
  # token set would gain nothing either.
  #
  # @param value [String, Boolean, nil] The field value
  # @return [Boolean, nil] true, false, or nil if unknown
  def parse_boolean_field(value)
    case value
    when true, 'true'
      true
    when false, 'false'
      false
    end
  end

  # Update the from_address, resetting verification state.
  #
  # Changing the sender address invalidates any prior DNS verification
  # (DKIM/SPF records are bound to the sender domain), so verified_at
  # is cleared and verification_status reverts to 'pending'.
  #
  # Both check outcomes are cleared too (nil = unknown): they are the old
  # address's, and verification_status is derived from them whenever a
  # check closes (computed_verification_status). The sender config PUT and
  # PATCH endpoints make the same reset in their own guarded writes.
  #
  # @param new_address [String] The new sender email address
  # @return [void]
  def update_from_address(new_address)
    update_stored!(
      from_address: new_address,
      verified_at: nil,
      verification_status: 'pending',
      dns_verified: nil,
      provider_verified: nil,
      updated: Familia.now.to_i,
    )
  end

  # Load the associated CustomDomain record.
  #
  # @return [CustomDomain, nil] The domain or nil if not found
  def custom_domain
    Onetime::CustomDomain.find_by_identifier(domain_id)
  end

  # Load the owning Organization via the CustomDomain.
  #
  # @return [Organization, nil] The organization or nil if not found
  def organization
    custom_domain&.primary_organization
  end

  # Validate that all required fields are present.
  #
  # @return [Array<String>] List of validation error messages
  def validation_errors
    errors = []

    errors << 'domain_id is required' if domain_id.to_s.empty?
    # Provider is optional - when empty, resolved from installation config
    if !provider.to_s.empty? && !PROVIDER_TYPES.include?(provider)
      errors << "provider must be one of: #{PROVIDER_TYPES.join(', ')}"
    end
    errors << 'from_address is required' if from_address.to_s.empty?

    errors
  end

  # Check if the configuration is valid.
  #
  # @return [Boolean] true if no validation errors
  def valid?
    validation_errors.empty?
  end

  # Record a verification check attempt with timing and optional error.
  #
  # Updates tracking fields for caching decisions and operational metrics.
  # Called by ValidateSenderDomain after each verification attempt.
  #
  # Written through record_job_result!: other fields keep their stored
  # values, check_count counts from the stored value, and nothing is
  # written once the record is gone or sends from another address.
  #
  # @param duration_ms [Integer] How long the check took in milliseconds
  # @param error [String, nil] Error message if the check failed
  # @return [void]
  def record_check_attempt(duration_ms, error = nil)
    stored, = self.class.record_job_result!(domain_id, from_address) do |config|
      config.last_check_at     = Familia.now.to_i
      config.check_duration_ms = duration_ms.to_i
      config.check_count       = (config.check_count.to_i + 1).to_s
      config.last_error        = error
      config.updated           = Familia.now.to_i
    end
    return unless stored

    adopt_stored_values!(
      [:last_check_at, :check_duration_ms, :check_count, :last_error, :updated].to_h { |name| [name, stored.public_send(name)] },
    )
  end

  # Check if a recent verification check was performed.
  #
  # Used for caching decisions to avoid excessive DNS lookups.
  #
  # @param max_age_seconds [Integer] Maximum age for a check to be considered recent
  # @return [Boolean] true if a check was performed within max_age_seconds
  def check_recent?(max_age_seconds = 300)
    return false if last_check_at.to_s.empty?

    (Familia.now.to_i - last_check_at.to_i) < max_age_seconds
  end

  # Check if the sender domain has been provisioned.
  #
  # A domain is considered provisioned when dns_records contains
  # normalized records from the provider API (SES, SendGrid, etc.).
  #
  # @return [Boolean] true if dns_records is populated
  def provisioned?
    data = dns_records&.value
    data.is_a?(Array) && !data.empty?
  end

  # Build DNS records required for email authentication.
  #
  # Returns the DNS records that must be configured at the domain registrar.
  # After provisioning, this returns the actual records from the provider,
  # with the organization's proof of the sender domain when it needs one,
  # enriched with per-record DNS check results when available.
  #
  # Each record includes:
  #   - type: DNS record type (CNAME, TXT, etc.)
  #   - name: DNS hostname
  #   - value: DNS record value
  #   - status: Overall verification status ('pending', 'verified', 'failed')
  #   - dns_exists: Whether the DNS record was found (from DnsRecordCheckWorker)
  #   - value_matches: Whether the DNS value matches provisioned value
  #
  # @return [Array<Hash>] DNS records for user to configure
  def required_dns_records
    return [] unless provisioned?

    data                   = sender_dns_records
    dns_checks             = dns_check_results&.value || []
    provider_data          = provider_dns_data&.value || {}
    provider_records       = provider_data['dns_records'] || []
    domain_provider_status = provider_data['status']

    # SES provisions an MX and an SPF TXT record at the same name.
    # Match the facts to the exact input the worker checked.
    checks_by_record = dns_checks.to_h do |fact|
      [fact.values_at('name', 'type', 'value'), fact]
    end

    data.map do |record|
      name        = record['name']
      is_optional = [true, 'true'].include?(record['optional'])
      check       = checks_by_record[[name, record['type'].to_s.upcase, record['value'].to_s]] unless is_optional

      # Per-record status from DNS check facts when available;
      # fall back to overall status only when no check data exists yet.
      # Optional records are never DNS-checked, so they stay 'pending'.
      per_record_status = if check
                            check['value_matches'] ? 'verified' : 'failed'
                          elsif is_optional || dns_checks.any?
                            'pending'
                          else
                            unchecked_record_status
                          end

      result             = {
        'type' => record['type'],
        'name' => name,
        'value' => record['value'],
        'status' => per_record_status,
      }
      result['optional'] = true if is_optional
      if check
        result['dns_exists']    = check['dns_exists']
        result['value_matches'] = check['value_matches']
        result['error']         = check['error'] if !check['value_matches'] && PUBLIC_DNS_ERRORS.include?(check['error'])
      end

      # The provider knows nothing of the organization's own record.
      next result.compact if Onetime::CustomDomain::SenderDomainProof.proof_record?(record)

      apply_provider_verification(result, provider_records, domain_provider_status, provider_data['raw_provider_response'])

      result.compact
    end
  end

  # The status of a DNS record while no record has a check result. A verified
  # sender stays verified while it is checked again, or when that check got no
  # answer; its status does not say what the check found for a record.
  def unchecked_record_status
    return 'pending' if verified? && (jobs_in_progress? || last_check_inconclusive?)

    verification_status || 'pending'
  end

  def ses_verification_details?(details, provider_records)
    provider_records.empty? && details.is_a?(Hash) && details.key?('dkim_tokens') && effective_provider == 'ses'
  end

  # SES reports DKIM and MAIL FROM separately. Limit each provider signal
  # to the matching records. DNS value checks remain independent.
  def ses_record_verified?(record, status, details)
    case record['type']
    when 'CNAME'
      domain = from_address.to_s.split('@', 2).last
      status == 'success' && Array(details['dkim_tokens']).any? do |token|
        record['name'] == "#{token}._domainkey.#{domain}" && record['value'] == "#{token}.dkim.amazonses.com"
      end
    when 'MX', 'TXT'
      details['mail_from_status'] == 'SUCCESS' && !record['name'].to_s.empty? &&
        record['name'] == details['mail_from_domain']
    else
      false
    end
  end

  # Set provider_verified on a record hash by matching against provider
  # DNS records, falling back to domain-level status.
  #
  # Lettermint uses 'active' for verified DNS records and 'verified'
  # at the domain level. provider_status_verified? accepts both.
  #
  # @param result [Hash] Record hash to annotate (mutated in place)
  # @param provider_records [Array<Hash>] Per-record provider data
  # @param domain_provider_status [String, nil] Domain-level provider status
  # @param details [Hash, nil] Provider-specific information from the latest check
  def apply_provider_verification(result, provider_records, domain_provider_status, details)
    if ses_verification_details?(details, provider_records)
      result['provider_verified'] = ses_record_verified?(result, domain_provider_status, details)
      return
    end

    name = result['name']
    if provider_records.any?
      provider_rec                = provider_records.find { |p| p['name'].to_s == name }
      record_status               = provider_rec&.dig('status')
      effective_status            = record_status || domain_provider_status
      result['provider_verified'] = provider_status_verified?(effective_status) unless effective_status.nil?
    elsif domain_provider_status
      result['provider_verified'] = provider_status_verified?(domain_provider_status)
    end
  end

  # Whether a provider status string indicates verified.
  #
  # Lettermint uses 'active' for verified DNS records and 'verified'
  # at the domain level. Other providers may use 'verified' directly.
  #
  # @param status [String] Provider status value
  # @return [Boolean]
  def provider_status_verified?(status)
    %w[verified active].include?(status.to_s.downcase)
  end

  # Check if both DNS and provider verification have completed.
  #
  # Used by the frontend to determine when polling can stop.
  #
  # @return [Boolean] true if both checks have run since last re-validate
  def both_checks_complete?
    !dns_check_completed_at.to_s.empty? && !provider_check_completed_at.to_s.empty?
  end

  # Resolve effective provider for this mailer config.
  #
  # Uses the config's provider field if set, otherwise falls back to the
  # installation-level sender provider (Mailer.determine_sender_provider).
  # The result is normalized (stripped, lowercased) so every consumer —
  # strategy dispatch, credential lookup, comparisons — sees a canonical
  # provider name and need not re-normalize.
  #
  # @return [String] Lowercased provider name, or '' if not resolvable
  def effective_provider
    resolved = provider.to_s.strip.downcase
    return resolved unless resolved.empty?

    # Fallback to installation-level sender provider, which itself
    # falls back to the sending transport (EMAILER_MODE).
    Onetime::Mail::Mailer.determine_sender_provider.to_s.strip.downcase
  end

  # @return [Familia::Lock] this domain's sender_identity_lock
  def sender_identity_lock
    self.class.sender_identity_lock(domain_id)
  end

  class << self
    # Serializes changes to a domain's sender identity at the mail provider:
    # provisioning (ProvisionSenderDomain) and teardown (DeleteSenderConfig,
    # and domain removal: RemoveDomain and Operations::Domains::Remove).
    # Providers key the identity by the from domain, and provisioning reuses
    # one that already exists. A provision that overlapped a teardown would
    # save DNS records for an identity the teardown then deletes, or, when a
    # domain removal deletes the record after its teardown, register an
    # identity that nothing records.
    #
    # The key is not one of the record's related fields. destroy! deletes
    # those, and a teardown destroys the record while it holds this lock.
    #
    # @param domain_id [String] CustomDomain identifier (objid)
    # @return [Familia::Lock]
    def sender_identity_lock(domain_id)
      Familia::Lock.new("domain:#{domain_id}:sender_identity")
    end

    # Writes a verification job's outcome to the stored record, and only
    # while that record still sends from +from_address+, the address the job
    # checked. A job runs for seconds after it loaded the record: meanwhile
    # the sender address can change (resetting verification) or the record
    # can be deleted, and the job's findings then describe neither. The
    # write goes through update_for_domain_if (GuardedConfigWrites), so the
    # job's fields land on the record as stored now and the rest keep their
    # values; a deleted record is never recreated.
    #
    # Inside GuardedConfigWrites.for_domain the domain counts too: once it
    # was removed or moved to another organization, nothing is written. A
    # definite no (+refuted+) is written after a move all the same. The
    # config moves with the domain and sends from the same address, so
    # without that write a verified sender would stay in use although the
    # check found that it is not. An outcome of false can only demote
    # (derive_verification_status).
    #
    # @param domain_id [String]
    # @param from_address [String] the address the job checked
    # @param refuted [Boolean] whether the outcome in the write is false
    # @yield [stored] the stored record; assign the job's fields
    # @return [Array(MailerConfig, Object), nil] the record as written and
    #   the block's value, or nil when nothing was written
    def record_job_result!(domain_id, from_address, refuted: false, &)
      if refuted
        return Onetime::Models::Features::GuardedConfigWrites.for_domain(nil) do
          record_job_result!(domain_id, from_address, &)
        end
      end

      update_for_domain_if(domain_id, ->(stored) { stored.from_address.to_s == from_address.to_s }, &)
    rescue Onetime::RecordNotFound
      nil # logged by the guard
    end

    # The outcome of a DNS record check (dns_verified) from its per-record
    # facts (BaseSenderStrategy#check_dns_records):
    #
    # - true: at least one record was checked and every one matched.
    # - false: a definite no. A record is missing, has another value, or
    #   occurs twice where only one may. Also when no record was checked
    #   (domain not provisioned, or every record optional): that is not a
    #   lookup without an answer, and never a pass.
    # - nil: no record was wrong, but a lookup got no answer (the fact has
    #   the lookup's error).
    #
    # @param records [Array<Hash>, nil]
    # @return [Boolean, nil]
    def dns_outcome(records)
      facts      = (records || []).map { |record| record.transform_keys(&:to_s) }
      mismatched = facts.reject { |fact| fact['value_matches'] == true }
      return facts.any? if mismatched.empty?

      answered = mismatched.any? { |fact| fact['error'].nil? || fact['error'] == 'ambiguous_record_set' }
      answered ? false : nil
    end

    # Find mailer config by domain ID.
    #
    # @param domain_id [String] CustomDomain identifier (objid)
    # @return [CustomDomain::MailerConfig, nil] The config or nil if not found
    def find_by_domain_id(domain_id)
      return nil if domain_id.to_s.empty?

      load(domain_id)
    end

    # Load sender config with graceful fallback.
    #
    # Wraps find_by_domain_id with broader error handling. Returns nil
    # on missing config or any error — callers treat nil as "use
    # system default sender config".
    #
    # @param domain_id [String] CustomDomain identifier (objid)
    # @return [CustomDomain::MailerConfig, nil] The config or nil
    def load_for_domain(domain_id)
      config = find_by_domain_id(domain_id)
      unless config
        OT.info "[MailerConfig] No sender config for domain_id=#{domain_id}, using global mailer"
        return nil
      end
      config
    rescue StandardError => ex
      OT.le "[MailerConfig] Failed to load sender config for domain_id=#{domain_id}: #{ex.message}"
      nil
    end

    # Check if a domain has mailer configuration.
    #
    # @param domain_id [String] CustomDomain identifier
    # @return [Boolean] true if mailer config exists
    def exists_for_domain?(domain_id)
      return false if domain_id.to_s.empty?

      exists?(domain_id)
    end

    # Create a new mailer config for a domain.
    #
    # @param domain_id [String] CustomDomain identifier
    # @param attrs [Hash] Configuration attributes
    # @return [CustomDomain::MailerConfig] The created config
    # @raise [Onetime::Problem] if config already exists or validation fails
    def create!(domain_id:, **attrs)
      raise Onetime::Problem, 'domain_id is required' if domain_id.to_s.empty?

      exists_message = 'Mailer config already exists for this domain'
      refuse_existing_config!(domain_id, exists_message)

      config = new(domain_id: domain_id)

      # Set provider and sender identity fields
      config.provider     = attrs[:provider] if attrs.key?(:provider)
      config.from_name    = attrs[:from_name] if attrs.key?(:from_name)
      config.from_address = attrs[:from_address] if attrs.key?(:from_address)
      config.reply_to     = attrs[:reply_to] if attrs.key?(:reply_to)
      config.enabled      = attrs[:enabled].to_s if attrs.key?(:enabled)

      # Set verification and mode fields
      config.verification_status = attrs[:verification_status] if attrs.key?(:verification_status)
      config.sending_mode        = attrs[:sending_mode] if attrs.key?(:sending_mode)

      # Initialize timestamps
      now            = Familia.now.to_i
      config.created = now
      config.updated = now

      unless config.valid?
        raise Onetime::Problem, config.validation_errors.join('; ')
      end

      save_new_config!(config, exists_message)

      # Set encrypted fields AFTER save so the AAD context includes
      # aad_fields values (Familia's build_aad uses record.exists? to
      # decide whether to include aad_fields in the AAD hash). Setting
      # api_key before save would encrypt with pre-save AAD, but reveal
      # after save computes post-save AAD -- causing decryption failure.
      if attrs.key?(:api_key)
        config.api_key = attrs[:api_key]
        config.commit_fields
      end

      config
    end

    # List all domain mailer configs.
    #
    # @return [Array<CustomDomain::MailerConfig>] All configs (newest first)
    def all
      instances.revrangeraw(0, -1).filter_map { |identifier| load(identifier) }
    end

    # Count of domains with mailer configuration.
    #
    # @return [Integer] Number of mailer configs
    def count
      instances.size
    end
  end
end
