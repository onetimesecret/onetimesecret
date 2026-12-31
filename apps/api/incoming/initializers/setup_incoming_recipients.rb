# apps/api/incoming/initializers/setup_incoming_recipients.rb
#
# frozen_string_literal: true

require 'digest/sha2'

require_relative '../../../../lib/onetime/incoming/recipient_email'

module Onetime
  module Initializers
    # SetupIncomingRecipients initializer
    #
    # Sets up recipient hashing for the incoming secrets feature.
    # Processes raw email addresses from config and creates:
    # 1. A lookup table mapping hashes to emails (for backend)
    # 2. Public recipient list with hashes only (for frontend)
    #
    # This prevents email addresses from being exposed in API responses
    # while still allowing the backend to send notifications.
    #
    # An entry that cannot receive a secret is skipped with a warning that gives
    # its position in the list and not its address.
    #
    # Runtime state set:
    # - Onetime.incoming_recipient_lookup
    # - Onetime.incoming_public_recipients
    #
    class SetupIncomingRecipients < Onetime::Boot::Initializer
      @depends_on = [:logging, :email_validation]
      @provides   = [:incoming_recipients]
      @optional   = true

      def should_skip?
        !OT.conf.get('features.incoming.enabled')
      end

      def execute(_context)
        raw_recipients = OT.conf.get('features.incoming.recipients', [])

        # Create lookup tables
        recipient_lookup  = {}
        public_recipients = []

        # Validate site secret before processing recipients.
        # A missing secret would cause all recipient hashes to be computed with
        # a predictable fallback, allowing offline enumeration of recipient hashes.
        site_secret = OT.conf.get('site.secret')
        if site_secret.nil? || site_secret.to_s.strip.empty?
          raise OT::Problem, '[IncomingSecrets] site.secret must be configured before enabling incoming secrets'
        end

        raw_recipients.each_with_index do |recipient, index|
          next if unset?(recipient)

          email, name = parse(recipient)

          # The position is the N of INCOMING_RECIPIENT_N. Leave the address
          # out of the log.
          if (problem = problem_with(recipient, email))
            OT.lw "[IncomingSecrets] Skipping recipient #{index + 1}: #{problem}"
            next
          end

          name = email.split('@').first if name.empty?

          # Generate a hash for this email
          # Use site secret as salt for consistency within process lifetime
          hash_key = Digest::SHA256.hexdigest("#{email}:#{site_secret}")

          # Store for backend lookup
          recipient_lookup[hash_key] = email

          # Store for frontend display (without email)
          public_recipients << {
            'digest' => hash_key,
            'display_name' => name,
          }

          OT.info "[IncomingSecrets] Registered recipient: #{name} (#{OT::Utils.obscure_email(email)}) [#{hash_key[0..7]}...]"
        end

        # Store in class instance variables for quick access
        Onetime.instance_variable_set(:@incoming_recipient_lookup, recipient_lookup.freeze)
        Onetime.instance_variable_set(:@incoming_public_recipients, public_recipients.freeze)

        OT.info "[IncomingSecrets] Initialized #{recipient_lookup.size} recipients"
      end

      private

      # An INCOMING_RECIPIENT_N variable that is not set reaches this list as
      # nil, and one that is set to nothing as an empty array. Both are normal.
      def unset?(recipient)
        case recipient
        when nil, String then recipient.to_s.strip.empty?
        when Array then recipient.all? { |value| value.to_s.strip.empty? }
        else false
        end
      end

      # Two formats have an email address:
      # - Array: ["email", "name"] or ["email"] (from env vars)
      # - Hash: { 'email' => "...", 'name' => "..." } (from YAML)
      #
      # @return [Array(String, String)] The email address and the display name,
      #   each empty when the entry has none
      def parse(recipient)
        email, name = case recipient
                      when Array then recipient
                      when Hash then recipient.values_at('email', 'name')
                      end
        [email.to_s.strip, name.to_s.strip]
      end

      # @return [String, nil] Why the entry cannot be used, or nil when it can
      def problem_with(recipient, email)
        unless recipient.is_a?(Array) || recipient.is_a?(Hash)
          return 'expected a list ([email, name]) or a mapping with an email key'
        end
        return 'no email address' if email.empty?

        'expected a single valid email address' unless Onetime::Incoming.valid_recipient_email?(email)
      end
    end
  end
end

# Module methods for accessing incoming recipient data
module Onetime # rubocop:disable Style/OneClassPerFile
  class << self
    # Returns the lookup table mapping hashes to email addresses
    # @return [Hash<String, String>] Hash mapping recipient hashes to emails
    def incoming_recipient_lookup
      @incoming_recipient_lookup || {}
    end

    # Returns the public recipients list (hashes and names only, no emails)
    # @return [Array<Hash>] Array of hashes with 'hash' and 'name' keys
    def incoming_public_recipients
      @incoming_public_recipients || []
    end

    # Look up an email address from a recipient hash
    # @param hash_key [String] The recipient hash
    # @return [String, nil] The email address if found, nil otherwise
    def lookup_incoming_recipient(hash_key)
      incoming_recipient_lookup[hash_key]
    end
  end
end
