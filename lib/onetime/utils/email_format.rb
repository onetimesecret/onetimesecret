# lib/onetime/utils/email_format.rb
#
# frozen_string_literal: true

module Onetime
  module Utils
    # EmailFormat - Basic email format check for model layer
    #
    # Provides format-only checking without DNS/SMTP probes. Use for
    # model-layer where Truemail may not be configured (prior to full
    # application boot).
    #
    # For validation at signup/invitation/share boundaries,
    # use Truemail via Logic::Base#valid_email? instead.
    #
    # For corruption guards in booted contexts, use Truemail :regex mode:
    #   Truemail.validate(email, with: :regex).result.valid?
    #
    module EmailFormat
      # Basic 3-part format check: local@domain.tld
      # Rejects obvious malformations without DNS lookups.
      BASIC_FORMAT = /\A[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\z/

      # Minimal 3-part shape check (local@domain.tld) with no charset
      # restrictions, so internationalized addresses BASIC_FORMAT would
      # reject still pass. Use where refusing a real-but-unusual address
      # is worse than accepting a malformed one (e.g. suppression-list
      # ingestion, legacy custid recognition).
      MINIMAL_FORMAT = /\A[^@\s]+@[^@\s]+\.[^@\s]+\z/

      # Loosest 2-part shape check (local@domain, no TLD required).
      # For heuristics over legacy/unlinked datastore rows where stored
      # addresses may lack a TLD entirely.
      LOOSE_FORMAT = /\A[^@\s]+@[^@\s]+\z/

      # One bare local@domain with no character that has a meaning in an
      # RFC 5322 address list: separators, brackets, quotes, comments. No TLD
      # is required, and internationalized addresses pass.
      SINGLE_MAILBOX = /\A[^@,;:<>()\[\]\\"[:space:][:cntrl:]]+@[^@,;:<>()\[\]\\"[:space:][:cntrl:]]+\z/

      # A mailbox with a display name: Name <local@domain>, or with the name
      # in quotation marks. Captures the address.
      NAMED_MAILBOX = /\A(?:"(?>(?:[^"\\]|\\.)*)"\s*|[^"<>,;:@()\[\]\\]*)<([^<>]+)>\z/

      # The start of an RFC 2047 encoded word. The mail gem decodes one inside
      # an address, so the decoded text can have separators and an "@" that
      # the text as submitted does not show.
      ENCODED_WORD_START = '=?'

      # GREEK QUESTION MARK. Unicode normalization turns it into ";", and
      # addresses are normalized after they are checked.
      GREEK_QUESTION_MARK = "\u{37E}"

      class << self
        # Whether the mail gem reads this value as the one mailbox that it
        # shows: no RFC 5322 separator, no encoded word. Truemail accepts
        # commas and encoded words in the local part, so a value can pass its
        # check and still address several people. Use this beside Truemail,
        # not in place of it.
        #
        # @param email [String] Bare address, no display name
        # @return [Boolean]
        def single_mailbox?(email)
          value = email.to_s
          # Compare in UTF-8: text in two encodings cannot be compared.
          value = if value.encoding == Encoding::BINARY
                    value.dup.force_encoding(Encoding::UTF_8)
                  else
                    value.encode(Encoding::UTF_8)
                  end
          return false unless value.valid_encoding? && SINGLE_MAILBOX.match?(value)

          [ENCODED_WORD_START, GREEK_QUESTION_MARK].none? { |text| value.include?(text) }
        rescue EncodingError
          false
        end

        # Delivery and replay accept a display name around a single mailbox.
        # Reject encoded words anywhere in the header, including the name.
        def single_recipient?(value)
          return false unless value.is_a?(String) && value.valid_encoding?

          recipient = value.strip
          mailbox   = recipient[NAMED_MAILBOX, 1] || recipient
          single_mailbox?(mailbox) && !recipient.include?(ENCODED_WORD_START)
        end

        # Check basic email format (no DNS, no Truemail dependency)
        #
        # @param email [String] Email address to validate
        # @return [Boolean] True if format matches
        def valid_format?(email)
          BASIC_FORMAT.match?(email.to_s)
        end
      end
    end
  end
end
