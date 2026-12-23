# lib/onetime/domain_validation/record_resolver.rb
#
# frozen_string_literal: true

require 'resolv'

module Onetime
  module DomainValidation
    # RecordResolver - Resolv::DNS for the sender DNS checks, which tells a
    # lookup without an answer from a name without records.
    #
    # Resolv::DNS returns an empty list for three different things: the name has
    # no such record (NXDOMAIN, or NOERROR without data), a nameserver reported
    # its own trouble (SERVFAIL, REFUSED and every other response code), or no
    # nameserver answered. Only the first says something about the name. Here
    # the other two raise a Resolv::ResolvError:
    #
    #   - Resolv::DNS::Config::OtherResolvError after a server failure
    #   - a plain Resolv::ResolvError once every nameserver timed out
    #
    # A server failure ends the lookup, as it does in Resolv: the nameservers
    # after it are not asked.
    #
    # Both sender strategy layers build their resolver here, so the two checks
    # of a sender read the same reply the same way:
    # DomainValidation::SenderStrategies::BaseStrategy and
    # Mail::SenderStrategies::BaseSenderStrategy.
    #
    # The domain ownership checks use DnsStubResolver, which has no Resolv
    # search list and reports the response code itself.
    #
    class RecordResolver < Resolv::DNS
      # @param timeout [Numeric] Seconds to wait for each nameserver
      # @return [RecordResolver] The caller closes it
      def self.build(timeout:)
        # A config hash replaces the system configuration instead of adding to
        # it, so the option is merged into what Resolv reads from
        # /etc/resolv.conf: without the nameservers every query would go to
        # 0.0.0.0.
        resolver          = new(Resolv::DNS::Config.default_config_hash.merge(raise_timeout_errors: true))
        resolver.timeouts = timeout
        resolver
      end

      def initialize(config_info = nil)
        super
        @config = Config.new(config_info)
      end

      # Resolv::DNS::Config#resolv yields each query and drops the errors the
      # block raises for a server failure.
      class Config < Resolv::DNS::Config
        # Resolv goes on to the names from the system's search list after
        # NXDOMAIN. The name itself is answered by then, so an error for one of
        # those does not count.
        def resolv(name)
          no_such_name   = false
          server_failure = nil

          super do |candidate, *query|
            yield candidate, *query
          rescue NXDomain
            no_such_name ||= candidate.to_s == name.to_s.chomp('.')
            raise
          rescue OtherResolvError
            server_failure = OtherResolvError.new("DNS server failure: #{name}")
            raise
          end

          raise server_failure if server_failure
        rescue Resolv::ResolvError
          raise unless no_such_name
        end
      end
    end
  end
end
