# lib/onetime/demo_mode.rb
#
# frozen_string_literal: true

require_relative 'secret_sharing_policy'
require_relative 'utils/strings'

module Onetime
  # A deployment setting. Neither a request nor a tenant can opt into (or
  # out of) destructive cleanup. All processes read the same three settings.
  class DemoMode < Data.define(:enabled, :purge_interval, :mail_allowed_domains)
    DEFAULT_INTERVAL = 1_200
    DOMAIN           = /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\z/

    alias enabled? enabled

    def self.from_env(env = ENV)
      enabled = Onetime::Utils::Strings.strict_bool!('DEMO_MODE', env['DEMO_MODE'], default: false)
      return new(false, nil, [].freeze) unless enabled

      seconds = env.fetch('DEMO_PURGE_INTERVAL', DEFAULT_INTERVAL.to_s)
      unless seconds.match?(/\A[1-9][0-9]*\z/) && seconds.to_i <= 2_147_483_647
        raise Onetime::ConfigError, 'DEMO_PURGE_INTERVAL must be a positive integer in seconds (max 2147483647)'
      end

      domains = env.fetch('MAIL_ALLOWED_DOMAINS', '').split(',', -1).map do |entry|
        domain = entry.strip.downcase
        unless domain.bytesize <= 253 && DOMAIN.match?(domain)
          raise Onetime::ConfigError, 'MAIL_ALLOWED_DOMAINS requires comma-separated exact domain names'
        end

        domain.freeze
      end
      new(true, seconds.to_i, domains.uniq.freeze)
    end

    def mail_disabled?
      enabled? && mail_allowed_domains.empty?
    end

    # The lifetime a share gets: every share is removed at the purge
    # interval, so none lives longer. Read by the code that stores a share
    # (Receipt.spawn_pair) and by the Incoming config, which shows the
    # lifetime that is stored.
    def cap_lifetime(seconds)
      enabled? ? [seconds, purge_interval].min : seconds
    end

    # The same limit as it is published to the create forms: the bootstrap
    # secret options and an organization's secret_lifetime limit. A form
    # cannot express less than SecretSharingPolicy::MIN_TTL and refuses to
    # submit under a lower ceiling, so a shorter interval is published as
    # that minimum. The stored lifetime is still the interval.
    #
    # @param seconds [Numeric] Float::INFINITY for no limit
    # @return [Numeric]
    def cap_published_lifetime(seconds)
      return seconds unless enabled?

      limit = [purge_interval, Onetime::SecretSharingPolicy::MIN_TTL].max
      [seconds, limit].min
    end

    # Require a single unambiguous mailbox per recipient. Do not pass a
    # display name, list or group to providers with different parsers.
    def permits_mail_to?(addresses)
      return true unless enabled?

      recipients = Array(addresses)
      recipients.any? && recipients.all? do |address|
        local, domain = address.to_s.split('@', 2)
        domain && local.match?(/\A[a-zA-Z0-9_+.'%-]+\z/) &&
          domain.ascii_only? && mail_allowed_domains.include?(domain.downcase)
      end
    end
  end

  def self.demo_mode
    @demo_mode ||= DemoMode.from_env
  end
end
