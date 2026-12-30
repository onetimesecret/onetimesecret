# lib/onetime/security/notice_email_limit.rb
#
# frozen_string_literal: true

require 'openssl'

module Onetime
  module Security
    # NoticeEmailLimit - a cap on the notices one address can receive
    #
    # A notice tells a person that something happened on their account: the
    # password changed, a new sign-in, a secret was revealed. The action that
    # sends it can be repeated at will by whoever is signed in, and the address
    # on an account is not always the address of the person who uses it. So one
    # account could fill the inbox of a person who has nothing to do with it.
    #
    # Onetime::Jobs::Publisher#enqueue_email asks {.permit?} for each template
    # in {TEMPLATES}, before the message reaches the queue or a fallback. That
    # is the one point every sender of these notices goes through, in both
    # authentication modes. Over the limit the notice is not sent and the action
    # itself goes on as usual.
    #
    # The cost: a held back notice can be about another secret, organization or
    # sign-in than the ones that were sent. The person can still see reveals on
    # the receipt pages and roles in the organization settings.
    #
    # Mail that a person needs to continue (verification, password reset,
    # sign-in links, invitations) and secret links are not notices and are not
    # counted here.
    #
    # Each template has its own counter for each address, so many reveals never
    # use up the allowance of a password change. The counter starts with the
    # first notice and expires one window later; a refused notice does not
    # extend it. The key has an HMAC of the normalized address under the site
    # secret, the same construction as VerificationEmailWindow, never the
    # address itself:
    #
    #   notice_email:{template}:{hmac}
    #
    # Redis errors propagate (fail closed), like the other gates in
    # lib/onetime/security/. Each sender of a notice rescues and logs, so the
    # action that caused the notice does not fail.
    #
    # Config (emailer.notice_limit): enabled, max_account_notices,
    # max_reveal_notices, window. A number that is not a positive integer means
    # the default. Set enabled: false, or the whole section to false, to turn
    # the limit off.
    module NoticeEmailLimit
      # Default notices per template, address and window.
      MAX_ACCOUNT_NOTICES = 10

      # These come one for each secret, revealed or about to expire, and a
      # person who shares many secrets can get many in an hour.
      MAX_REVEAL_NOTICES = 30

      # Default window in seconds (1 hour).
      WINDOW = 3600

      # template => [key of the recipient in the template data, limit setting,
      # default limit]
      TEMPLATES = {
        password_changed: [:email_address, 'max_account_notices', MAX_ACCOUNT_NOTICES],
        new_login_alert: [:email_address, 'max_account_notices', MAX_ACCOUNT_NOTICES],
        mfa_enabled: [:email_address, 'max_account_notices', MAX_ACCOUNT_NOTICES],
        mfa_disabled: [:email_address, 'max_account_notices', MAX_ACCOUNT_NOTICES],
        sign_in_methods_removed: [:email_address, 'max_account_notices', MAX_ACCOUNT_NOTICES],
        role_changed: [:email_address, 'max_account_notices', MAX_ACCOUNT_NOTICES],
        member_removed: [:email_address, 'max_account_notices', MAX_ACCOUNT_NOTICES],
        secret_revealed: [:recipient, 'max_reveal_notices', MAX_REVEAL_NOTICES],
        expiration_warning: [:recipient, 'max_reveal_notices', MAX_REVEAL_NOTICES],
      }.freeze

      KEY_PREFIX    = 'notice_email'
      DIGEST_DOMAIN = 'notice_email.address.v1'

      # Count and start the window in one step, so that a counter without an
      # expiry cannot stay behind.
      COUNT_SCRIPT = <<~LUA
        local current = redis.call('INCR', KEYS[1])
        if current == 1 then
          redis.call('EXPIRE', KEYS[1], tonumber(ARGV[1]))
        end
        return current
      LUA

      module_function

      # Count this notice and say whether it may be sent.
      #
      # True without a count for a template that is not a notice, for a blank
      # address (the template refuses it) and when the limit is off.
      #
      # @param template [Symbol, String]
      # @param data [Hash] template data, with symbol keys
      # @return [Boolean]
      def permit?(template, data)
        recipient_key, max_setting, default_max = TEMPLATES[template.to_sym]
        return true if recipient_key.nil? || !enabled?

        address = data[recipient_key]
        key     = key_for(template, address)
        return true if key.nil?

        max    = positive_setting(max_setting, default_max)
        window = positive_setting('window', WINDOW)
        count  = redis.eval(COUNT_SCRIPT, keys: [key], argv: [window]).to_i
        return true if count <= max

        # Once per window: the log must not grow with each refused notice.
        if count == max + 1
          OT.le "[notice-email-limit] #{template} to #{OT::Utils.obscure_email(address)} held back " \
                "(#{max} per address per #{window}s)"
        end
        false
      end

      # @return [String, nil] the Redis key, nil for a blank address
      def key_for(template, address)
        normalized = OT::Utils.normalize_email(address)
        return nil if normalized.empty?

        digest = OpenSSL::HMAC.hexdigest(
          OpenSSL::Digest.new('sha256'),
          Onetime::Runtime.security.global_secret.to_s,
          "#{DIGEST_DOMAIN}:#{normalized}",
        )
        "#{KEY_PREFIX}:#{template}:#{digest}"
      end

      def redis
        Onetime::Customer.dbclient
      end

      # On unless the config says enabled: false.
      def enabled?
        setting('enabled', true) != false
      end

      def positive_setting(name, default)
        value = Integer(setting(name, nil).to_s, 10, exception: false)
        value&.positive? ? value : default
      end

      def setting(name, default)
        section.fetch(name, nil).then { |value| value.nil? ? default : value }
      end

      def section
        value = OT.conf.get(%w[emailer notice_limit], {})
        return value if value.is_a?(Hash)

        value == false ? { 'enabled' => false } : {}
      end
    end
  end
end
