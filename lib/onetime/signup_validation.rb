# lib/onetime/signup_validation.rb
#
# frozen_string_literal: true

#
# Onetime::SignupValidation - Shared email validation for signup flows
#
# Provides per-domain validation strategy resolution with global config fallback.
# Used by both regular signup (CreateAccount) and SSO signup (before_omniauth_create_account).
#
# Resolution order:
#   1. If display_domain provided → reuse the request's CustomDomain lookup → load SignupConfig
#   2. If SignupConfig exists and is enabled → use its validation strategy
#   3. Otherwise → fall back to global allowed_signup_domains config
#
require_relative 'utils/email_format'

module Onetime
  module SignupValidation
    extend self

    # Mirrors the `accounts.valid_email` CHECK constraint
    # (apps/web/auth/migrations/001_initial.rb) so a claim rejected by the
    # database is also rejected here, before it ever reaches the INSERT.
    #
    # The CHECK is PostgreSQL-only (SQLite stores email as a plain String —
    # see that migration), so an SSO/OmniAuth email guard that only counts
    # '@' characters lets shapes through that 500 on the CHECK (internal
    # spaces, comma/semicolon in either part, a dotless domain) — the
    # Sequel::CheckConstraintViolation surfaces as the frozen-loading-screen
    # failure #3478 exists to prevent. Duplicating the pattern here — rather
    # than only relying on the database to raise — keeps the guard effective
    # on SQLite installs too, whose primary CI leg has no CHECK to catch a
    # regression of this kind.
    #
    # Anchored with \A/\z, not ^/$: Ruby's ^/$ match at line boundaries, so
    # "ok@example.com\nbad" would pass a ^/$ guard here and still be
    # rejected by PG (whose ^/$ are string anchors) — reintroducing the 500
    # this exists to prevent (#3971).
    VALID_EMAIL_PATTERN = /\A[^,;@ \r\n]+@[^,@; \r\n]+\.[^,@; \r\n]+\z/

    # Longest address an account can have, in bytes. The same limit as
    # Rodauth's login_maximum_bytes, which applies to a password sign-up but
    # not to an account that an SSO sign-in creates.
    MAX_EMAIL_BYTES = 255

    # Stricter than the CHECK in two respects: the address is at most
    # MAX_EMAIL_BYTES long, and it is one mailbox to a mail parser
    # (EmailFormat.single_mailbox?). The length comes first, so the patterns
    # never run on a longer value.
    #
    # @param email [String] Email address to validate
    # @return [Boolean] true if the email matches the accounts.valid_email shape
    def structurally_valid_email?(email)
      return false if email.to_s.bytesize > MAX_EMAIL_BYTES

      email.to_s.match?(VALID_EMAIL_PATTERN) && Onetime::Utils::EmailFormat.single_mailbox?(email)
    end

    # Validate an email address for signup, with per-domain strategy support.
    #
    # @param email [String] Email address to validate
    # @param display_domain [String, nil] The custom domain context (from request)
    # @param custom_domain_lookup [CustomDomain::Lookup, nil] The request's resolved domain
    # @param domain_strategy [Symbol, String, nil] The request's host classification
    # @return [Boolean] true if email is allowed for signup
    # @raise [Onetime::SignupPolicyUnavailable] on an unreadable non-operator
    #   policy, including a failed read behind allow_base_domain
    def valid_signup_email?(email, display_domain: nil, custom_domain_lookup: nil, domain_strategy: nil)
      # The policies below compare the domain after the "@". That says where
      # the mail goes only if the address is one mailbox.
      return false unless Onetime::Utils::EmailFormat.single_mailbox?(email)

      signup_config, custom_domain = resolve_signup_policy(
        display_domain,
        custom_domain_lookup: custom_domain_lookup,
        domain_strategy: domain_strategy,
      )
      # The record that found the config also serves allow_base_domain,
      # so the model does not read it again.
      return signup_config.valid_signup_email?(email, domain: custom_domain) if signup_config

      # Fall back to global config
      global_allowed_domains?(email)
    end

    # Check email against global allowed_signup_domains config.
    #
    # @param email [String] Email address to validate
    # @return [Boolean] true if domain is allowed or no restrictions configured
    def global_allowed_domains?(email)
      allowed_domains = OT.conf.get('site.authentication.allowed_signup_domains')

      # No restrictions configured - allow all domains
      return true if allowed_domains.nil? || allowed_domains.empty?

      # Extract domain from email
      email_parts = email.to_s.strip.downcase.split('@')

      # Reject malformed emails
      return false if email_parts.length != 2

      email_domain = email_parts.last

      # Reject empty domain
      return false if email_domain.nil? || email_domain.empty?

      # Case-insensitive domain matching
      normalized_domains = allowed_domains.compact.map(&:downcase)
      normalized_domains.include?(email_domain)
    end

    # Resolve the SignupConfig for a given display_domain.
    #
    # Useful when caller needs access to the config object itself,
    # not just the validation result.
    #
    # @param display_domain [String] The custom domain context
    # @param custom_domain_lookup [CustomDomain::Lookup, nil] The request's resolved domain
    # @param domain_strategy [Symbol, String, nil] The request's host classification
    # @return [CustomDomain::SignupConfig, nil] The enabled config or nil
    # @raise [Onetime::SignupPolicyUnavailable] on an unreadable non-operator policy
    def resolve_signup_config(display_domain, custom_domain_lookup: nil, domain_strategy: nil)
      resolve_signup_policy(
        display_domain,
        custom_domain_lookup: custom_domain_lookup,
        domain_strategy: domain_strategy,
      ).first
    end

    private

    # resolve_signup_config, plus the CustomDomain record the config was
    # found by.
    #
    # @return [Array(CustomDomain::SignupConfig, CustomDomain), Array(nil, nil)]
    # @raise [Onetime::SignupPolicyUnavailable] on an unreadable non-operator policy
    def resolve_signup_policy(display_domain, custom_domain_lookup: nil, domain_strategy: nil)
      return [nil, nil] if display_domain.nil?

      lookup        = custom_domain_lookup
      unless lookup.is_a?(CustomDomain::Lookup) && lookup.host.to_s.casecmp?(display_domain.to_s)
        lookup = CustomDomain::Lookup.read(display_domain)
      end
      # Absence permits global fallback; a failed policy read does not.
      custom_domain = lookup.record!
      return [nil, nil] unless custom_domain

      signup_config = CustomDomain::SignupConfig.find_by_domain_id(custom_domain.identifier)
      return [nil, nil] unless signup_config&.enabled?

      [signup_config, custom_domain]
    rescue Redis::BaseError => ex
      OT.le "[signup] Sign-up validation policy lookup failed host=#{display_domain} #{ex.class}"
      [CustomDomain::SignupConfig.resolve_lookup_failure(domain_strategy: domain_strategy), nil]
    end
  end
end
