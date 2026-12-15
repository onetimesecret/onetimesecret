# lib/onetime/models/custom_domain/chores/remove_orphaned_approximated_vhosts.rb
#
# frozen_string_literal: true

# Housekeeping chore: Delete Approximated virtual hosts that were orphaned
# when the validation strategy moved off `approximated`, for the whole system
# or for one domain (CustomDomain#validation_strategy, ADR-015), and clear
# the Approximated-era vhost state stored on the CustomDomain record.
#
# Background:
#   Under the `approximated` strategy a custom domain gets a vhost on
#   Approximated's cluster once it is verified (VerifyDomain stores the API's
#   `data` object verbatim in the `vhost` field; records added before vhost
#   creation moved to verification got one when added). After a cutover the
#   remote vhost keeps existing (billable, and still able to terminate TLS for
#   the hostname if DNS points there). CaddyOnDemandStrategy replaces stale UI
#   fields with its current probe data and marks that blob as still requiring
#   Approximated cleanup. An ordinary `source: tls_probe` blob is not vhost
#   state; one carrying the cleanup marker is.
#
# Deleting a vhost that still serves traffic is a customer outage that we
# cannot undo without re-provisioning and a new certificate. Every guard
# therefore fails closed, and an indeterminate answer never deletes.
#
# Behaviour (idempotent; skips return nil, a cleared record returns true):
#
#   1. no vhost state on the record                    → silent skip
#   2. the domain's strategy (its own override, else
#      the system's) is approximated, or not set       → skip (vhost is live)
#   3. no Approximated API key configured              → skip, state kept (it
#                                                        is the only record
#                                                        that a vhost exists)
#   4. stored vhost content is not a JSON object       → warn + skip (corrupt
#                                                        data; which hostname
#                                                        it belongs to cannot
#                                                        be checked, so it
#                                                        needs manual review)
#      stored incoming_address ≠ display_domain        → log + skip (renamed
#                                                        domain; the old name
#                                                        may belong to someone
#                                                        else now)
#   5. no proxy_ip / proxy_host to compare against,
#      or proxy_host does not resolve                  → skip (indeterminate)
#   6. domain has no A/AAAA answer (NXDOMAIN, SERVFAIL
#      and timeout are indistinguishable via Resolv)   → skip (indeterminate)
#   7. domain resolves to the Approximated cluster,
#      or CNAMEs to proxy_host                         → skip (still served)
#      (an address or proxy_host listed in
#      APPROXIMATED_VHOST_CLEANUP_TAKEN_OVER is not
#      the cluster any more; see "Edge takeover")
#   8. DNS has moved, dry run (the default)            → log candidate. For
#                                                        :taken_over, read
#                                                        and log API verdict
#   9. DNS has moved, apply mode:
#      a. live vhost lookup says not found             → clear state, true
#      b. live vhost is ACTIVE_SSL_PROXIED, resolving,
#         hit by traffic, UNKNOWN or unreadable        → log + skip
#         (for :taken_over, require recent apx_hit
#         false in place of is_resolving)
#      c. live vhost is idle                           → DELETE; on success or
#                                                        not-found clear state,
#                                                        log, true
#      d. any other API failure                        → raise CleanupFailed
#                                                        (transport errors
#                                                        propagate as-is),
#                                                        state kept, retried
#                                                        on the next run
#
# Why DNS alone is not enough (9b): a host fronted by another proxy (e.g. a
# Cloudflare CNAME setup) resolves to that proxy while its requests still
# reach the Approximated cluster. Approximated reports that case as
# ACTIVE_SSL_PROXIED, so its own view of the vhost has to agree with ours.
#
# Edge takeover: when this install's edge starts answering on an address
# customers used to reach Approximated through (the proxy_host name is
# repointed, or a proxy_ip address is moved to our load balancer), every
# domain still pointing there resolves to "the cluster" and guard 7 would
# skip it forever. List those addresses in APPROXIMATED_VHOST_CLEANUP_TAKEN_OVER
# (comma or space separated: proxy_host and/or addresses or CIDR ranges
# inside proxy_ip). Then:
#
#   - a CNAME to a listed proxy_host is evidence of our edge, and that name's
#     addresses are no longer added to the cluster;
#   - an answer inside a listed range is ours, not the cluster's;
#   - addresses still in proxy_ip and not listed stay the cluster, so a
#     domain pointing at them (the ingress IP customers left on approximated)
#     is still skipped;
#   - both A and AAAA must answer, even if one family has no records;
#   - a domain whose every address is ours (or which CNAMEs to a listed
#     proxy_host) is :taken_over. Approximated's is_resolving compares DNS
#     with addresses it believes are its own. A takeover instead requires
#     apx_hit false from a monitoring check within the last five minutes.
#
# An entry that is neither proxy_host nor inside proxy_ip is ignored with a
# warning: the mode only reclassifies Approximated's own addresses. The
# strategy guard (2) still applies, so a domain left on approximated is never
# a candidate however DNS looks.
#
# Exceptions propagate to HousekeepingJob#run_chores_for, which counts them
# under `errors` and continues with the next record.
#
# Never touched: verified, verified_by_override, resolving, and the TXT
# validation fields. Ownership does not depend on which edge serves the
# domain.
#
# Apply mode is opt-in because HousekeepingJob runs every registered
# CustomDomain chore nightly and the framework has no dry-run or on-demand
# flag. Without the environment variable the chore reports candidates and
# reads provider status for :taken_over domains:
#
#   bin/ots housekeeping run Onetime::CustomDomain remove_orphaned_approximated_vhosts
#   APPROXIMATED_VHOST_CLEANUP=apply bin/ots housekeeping run Onetime::CustomDomain remove_orphaned_approximated_vhosts
#   APPROXIMATED_VHOST_CLEANUP_TAKEN_OVER=proxy.example.net bin/ots housekeeping run Onetime::CustomDomain remove_orphaned_approximated_vhosts
#
# Keep APPROXIMATED_API_KEY and APPROXIMATED_PROXY_IP / APPROXIMATED_PROXY_HOST
# configured until the chore reports nothing left, then remove this file.

require 'ipaddr'
require 'json'
require 'resolv'

require_relative '../../../domain_validation/address_resolver'
require_relative '../../../domain_validation/features'
require_relative '../../../domain_validation/approximated_client'
require_relative '../../../domain_validation/ascii_hostname'
require_relative '../../../operations/sender_identity_lease'

module Onetime
  module Chores
    # Callable chore (Familia accepts any object responding to #call). Every
    # collaborator is injected so specs never touch the network; the defaults
    # are resolved at call time because this file loads before OT.conf does.
    class RemoveOrphanedApproximatedVhosts
      CHORE_NAME = :remove_orphaned_approximated_vhosts

      # Set to APPLY_VALUE to let the chore delete. Anything else is a dry run.
      APPLY_ENV   = 'APPROXIMATED_VHOST_CLEANUP'
      APPLY_VALUE = 'apply'

      # Approximated addresses this install's edge now answers on (see "Edge
      # takeover" above). Read on every call, like APPLY_ENV.
      TAKEN_OVER_ENV = 'APPROXIMATED_VHOST_CLEANUP_TAKEN_OVER'

      # Seconds to wait after each Approximated API call. Same figure
      # VerifyDomain uses between calls in bulk mode.
      API_PAUSE = 0.5

      # Approximated's status for a vhost that serves traffic through another
      # proxy. DNS cannot see this case.
      PROXIED_STATUS = 'ACTIVE_SSL_PROXIED'
      UNKNOWN_STATUS = 'UNKNOWN'

      TAKEOVER_MONITOR_MAX_AGE = 5 * 60 # seconds

      # ApproximatedClient raises this text for a 404 (VerifyDomain matches on
      # the same string in #vhost_not_found?).
      NOT_FOUND_TEXT = 'Could not find Virtual Host'

      # Fields removed once the remote vhost is gone.
      CLEARED_FIELDS = [:vhost, :vhost_fetch_failed_at].freeze

      # Raised when the Approximated API fails in a way that is not "vhost not
      # found". Local state is left alone so the next run retries.
      class CleanupFailed < StandardError; end

      # Address lookup over the system resolvers. An empty answer is "no
      # evidence": Resolv reports NXDOMAIN, SERVFAIL, REFUSED and a timeout
      # the same way, so the caller must not read it as "points nowhere".
      class DnsLookup
        Snapshot = Onetime::DomainValidation::AddressResolver::Snapshot

        TIMEOUTS = [2, 3].freeze # seconds per attempt

        # @param hostname [String]
        # @param require_complete [Boolean] require a successful A and AAAA lookup
        # @return [Snapshot] addresses as strings, cnames lowercased without
        #   the trailing dot; both empty when the lookup failed
        def lookup(hostname, require_complete: false)
          return Onetime::DomainValidation::AddressResolver.new.lookup_complete(hostname) if require_complete

          # The trailing dot keeps resolv.conf's search list out of the lookup.
          fqdn = "#{hostname.to_s.strip.chomp('.')}."

          Resolv::DNS.open do |dns|
            dns.timeouts = TIMEOUTS
            addresses    = dns.getaddresses(fqdn)
            cnames       = dns.getresources(fqdn, Resolv::DNS::Resource::IN::CNAME)

            Snapshot.new(
              addresses: addresses.map(&:to_s),
              cnames: cnames.map { |rr| rr.name.to_s.downcase.chomp('.') },
            )
          end
        rescue StandardError => ex
          OT.ld "[DnsLookup] #{hostname}: #{ex.class}: #{ex.message}"
          Snapshot.new(addresses: [], cnames: [])
        end
      end

      # @param client [Module, nil] Approximated HTTP client (default: ApproximatedClient)
      # @param resolver [#lookup, nil] returns a DnsLookup::Snapshot (default: DnsLookup)
      # @param features [Module, nil] config accessor (default: DomainValidation::Features)
      # @param apply [Boolean, nil] only `true` deletes, nil reads APPLY_ENV, anything
      #   else (false, or a non-boolean such as 'true') is a dry run
      # @param pause [Numeric] seconds to wait after each API call
      # @param sleeper [#call] receives the pause (default: Kernel#sleep)
      # @param taken_over [String, Array<String>, nil] taken-over proxy_host
      #   and proxy_ip entries; nil reads TAKEN_OVER_ENV
      def initialize(client: nil, resolver: nil, features: nil,
                     apply: nil, pause: API_PAUSE, sleeper: nil, taken_over: nil)
        @client     = client
        @resolver   = resolver
        @features   = features
        @apply      = apply
        @pause      = pause
        @sleeper    = sleeper
        @taken_over = taken_over

        # Entries of the takeover list already warned about.
        @warned_ignored_takeover = []
      end

      # @param domain [Onetime::CustomDomain]
      # @return [true, nil] true when the record's vhost state was cleared
      # @raise [CleanupFailed] the Approximated API failed; state untouched
      def call(domain)
        return unless vhost_state?(domain)

        name = domain.display_domain.to_s.strip.downcase
        return skip(domain, 'record has no display_domain') if name.empty?
        return skip(domain, 'strategy for this domain is approximated or not set') unless strategy_permits_cleanup?(domain)
        return skip(domain, 'no Approximated API key configured') unless api_key_configured?
        return skip(domain, 'unparseable vhost data; needs manual review', level: :warn) unless vhost_parseable?(domain)
        return skip(domain, 'stored vhost belongs to another hostname', level: :warn) unless vhost_matches_domain?(domain)

        evidence = dns_evidence(name)
        return skip(domain, "DNS evidence is #{evidence}") unless MOVED_EVIDENCE.include?(evidence)

        apply = apply?
        if !apply && evidence == :moved
          logger.info 'Dry run: DNS has moved off Approximated; vhost is a deletion candidate',
            chore: CHORE_NAME,
            domain: name,
            domain_extid: domain.extid,
            evidence: evidence,
            apply_with: "#{APPLY_ENV}=#{APPLY_VALUE}"
          return
        end

        cleanup_vhost(domain, name, evidence, apply: apply)
      end

      # DNS answers that let the chore go on to the live vhost check.
      MOVED_EVIDENCE = [:moved, :taken_over].freeze

      # 1a. The strategy in effect for the domain must be known and must not
      # be approximated. A domain with its own override (ADR-015) is judged
      # by that: one moved to caddy_on_demand is a candidate while the
      # install is still on approximated, and one held on approximated is
      # skipped after the install has moved. Without an override the install
      # strategy decides, and a blank value there is treated as unknown
      # rather than as the passthrough default.
      #
      # @param domain [Onetime::CustomDomain, nil]
      # @return [Boolean]
      def strategy_permits_cleanup?(domain = nil)
        # Read from the record, not from the injected config accessor: the
        # override is a property of the domain.
        override = Onetime::DomainValidation::Features.override_strategy_name(domain)
        return override != 'approximated' unless override.nil?

        name = strategy_name.to_s.strip.downcase
        return false if name.empty? || name == 'approximated'

        !features.approximated?
      end

      # 1b. @return [Boolean]
      def api_key_configured?
        !features.api_key.to_s.strip.empty?
      end

      # `source` value CaddyOnDemandStrategy::VHOST_SOURCE puts on the status
      # blob it writes from its own probe. Approximated's payload has no
      # `source` key.
      PROBE_SOURCE                 = 'tls_probe'
      APPROXIMATED_CLEANUP_PENDING = 'approximated_vhost_pending_cleanup'

      # 1c. Apart from that probe blob, `vhost` is only ever written from an
      # Approximated API response, so any other content is Approximated-era
      # state. Unparseable content still counts as state so that it is
      # reported (see #vhost_parseable?) instead of silently ignored.
      #
      # @param domain [Onetime::CustomDomain]
      # @return [Boolean]
      # Also called by Operations::Domains::Teardown, which deletes the
      # leftover vhost of a domain being removed. Remove that call together
      # with this file.
      def vhost_state?(domain)
        raw = domain.vhost
        return false if probe_blob?(domain, raw)
        return !raw.empty? if raw.is_a?(Hash)

        !['', '{}', 'null'].include?(raw.to_s.strip)
      end

      # The substring test avoids parsing every Approximated blob twice.
      #
      # @return [Boolean]
      def probe_blob?(domain, raw)
        if raw.is_a?(Hash)
          return raw['source'] == PROBE_SOURCE && raw[APPROXIMATED_CLEANUP_PENDING] != true
        end
        return false unless raw.to_s.include?(PROBE_SOURCE)

        stored = stored_vhost(domain)
        !stored.nil? &&
          stored['source'] == PROBE_SOURCE &&
          stored[APPROXIMATED_CLEANUP_PENDING] != true
      end

      # Content that is not a JSON object (garbage, a JSON array or scalar)
      # cannot tell us which hostname the vhost was created for, so the rename
      # guard below has nothing to check. Skip and leave it for an operator.
      #
      # @param domain [Onetime::CustomDomain]
      # @return [Boolean] true when the stored content is a Hash
      def vhost_parseable?(domain)
        !stored_vhost(domain).nil?
      end

      # A renamed domain keeps the vhost JSON of its old hostname. Deleting by
      # the new name would miss it and deleting by the old name could hit a
      # vhost that now serves a different record.
      #
      # @param domain [Onetime::CustomDomain]
      # @return [Boolean] true when the stored address is absent or matches;
      #   false when the stored content cannot be read
      def vhost_matches_domain?(domain)
        stored = stored_vhost(domain)
        return false if stored.nil?

        incoming = stored['incoming_address'].to_s.strip.downcase
        incoming.empty? || incoming == domain.display_domain.to_s.strip.downcase
      end

      # 1d, first half: where does the domain resolve from here?
      #
      # proxy_ip may list several entries separated by commas or whitespace.
      # Each is a single address or a CIDR range (203.0.113.0/24); a range
      # covers every address inside it. Entries that do not parse are ignored.
      #
      # Entries of TAKEN_OVER_ENV (see "Edge takeover") take part only when
      # they name proxy_host or fall inside proxy_ip.
      #
      # @param name [String] display domain
      # @return [Symbol] :moved, :taken_over, :on_approximated, :indeterminate
      def dns_evidence(name)
        lookup_name = Onetime::DomainValidation::AsciiHostname.call(name)
        proxy_host  = normalize_host(features.proxy_host)
        cluster     = parse_networks(features.proxy_ip.to_s.split(/[\s,]+/))
        takeover    = takeover_for(proxy_host, cluster)
        host_taken  = !proxy_host.empty? && takeover[:host] == proxy_host
        lookup_opts = host_taken || takeover[:networks].any? ? { require_complete: true } : {}

        unless proxy_host.empty? || host_taken
          host_addresses = parse_networks(resolver.lookup(proxy_host, **lookup_opts).addresses)
          # A cluster hostname we cannot resolve leaves the comparison blind.
          return :indeterminate if host_addresses.empty?

          cluster |= host_addresses
        end

        classify_dns(
          resolver.lookup(lookup_name, **lookup_opts),
          cluster,
          host_taken ? '' : proxy_host,
          taken_over: takeover[:networks],
          taken_over_host: host_taken ? proxy_host : '',
        )
      rescue Onetime::DomainValidation::AsciiHostname::ConversionError => ex
        OT.ld "[#{self.class.name.split('::').last}] Cannot resolve #{name.inspect}: #{ex.message}"
        :indeterminate
      end

      # Pure comparison of a lookup against the cluster's addresses.
      #
      # A taken-over address is checked before the cluster, so a single
      # address taken out of a proxy_ip range counts as ours.
      #
      # @param snapshot [DnsLookup::Snapshot]
      # @param cluster [Array<String, IPAddr>] Approximated addresses and CIDR ranges
      # @param proxy_host [String] Approximated CNAME target, may be empty
      # @param taken_over [Array<String, IPAddr>] cluster addresses and ranges
      #   this install's edge now answers on
      # @param taken_over_host [String] former proxy_host now pointing at this
      #   install's edge, may be empty
      # @return [Symbol] :moved, :taken_over, :on_approximated, :indeterminate
      def classify_dns(snapshot, cluster, proxy_host, taken_over: [], taken_over_host: '')
        networks = parse_networks(cluster)
        taken    = parse_networks(taken_over)
        # Without any known Approximated address there is nothing to compare
        # against. Under a takeover the cluster may be empty because all of it
        # is ours now.
        return :indeterminate if networks.empty? && taken.empty? && taken_over_host.empty?

        addresses = parse_networks(snapshot.addresses)
        return :indeterminate if addresses.empty?

        ours = addresses.map { |address| in_cluster?(taken, address) }
        return :on_approximated if addresses.zip(ours).any? { |address, mine| !mine && in_cluster?(networks, address) }
        return :on_approximated if !proxy_host.empty? && snapshot.cnames.include?(proxy_host)
        return :taken_over if !taken_over_host.empty? && snapshot.cnames.include?(taken_over_host)
        return :taken_over if ours.all?

        :moved
      end

      # Parses TAKEN_OVER_ENV (or the injected list) and keeps the entries
      # that name Approximated's own addresses: proxy_host itself, or an
      # address or range wholly inside a proxy_ip entry. Others are warned
      # about once per value and ignored.
      #
      # @param proxy_host [String] normalized proxy_host, may be empty
      # @param cluster [Array<IPAddr>] parsed proxy_ip entries
      # @return [Hash] :host (String, may be empty) and :networks (Array<IPAddr>)
      def takeover_for(proxy_host, cluster)
        host     = ''
        networks = []

        taken_over_entries.each do |entry|
          network = parse_networks([entry]).first
          if network.nil?
            next host = proxy_host if !proxy_host.empty? && normalize_host(entry) == proxy_host
          elsif cluster.any? { |range| covers?(range, network) }
            next networks << network
          end

          warn_ignored_takeover(entry)
        end

        { host: host, networks: networks.uniq }
      end

      # @return [Array<String>]
      def taken_over_entries
        raw = @taken_over.nil? ? ENV.fetch(TAKEN_OVER_ENV, nil) : @taken_over
        Array(raw).flat_map { |value| value.to_s.split(/[\s,]+/) }.reject(&:empty?)
      end

      # 1d, second half: does Approximated itself still see traffic?
      #
      # @param data [Hash, nil] 'data' from get_vhost_by_incoming_address
      # @param ignore_resolving [Boolean] true when DNS points only at
      #   addresses this install's edge took over, where Approximated's
      #   is_resolving (a DNS comparison against those same addresses) says
      #   nothing about where traffic goes
      # @return [Symbol] :idle, :serving, :indeterminate
      def classify_live_vhost(data, ignore_resolving: false)
        return :indeterminate unless data.is_a?(Hash)

        status = data['status'].to_s
        return :indeterminate if status.empty? || status == UNKNOWN_STATUS
        return :serving if status == PROXIED_STATUS
        return :serving if data['apx_hit'] == true

        if ignore_resolving == true
          return :indeterminate unless data['apx_hit'] == false && recent_monitoring_check?(data)

          return :idle
        end
        return :serving if data['is_resolving'] == true
        return :indeterminate unless data['is_resolving'] == false

        :idle
      end

      private

      def recent_monitoring_check?(data)
        checked_at = data['last_monitored_unix']
        return false unless checked_at.is_a?(Integer)

        (OT.now.to_i - checked_at).between?(0, TAKEOVER_MONITOR_MAX_AGE)
      end

      def cleanup_vhost(domain, name, evidence, apply:)
        return cleanup_vhost_after_lock(domain, name, evidence, apply: false) unless apply

        lock  = Onetime::CustomDomain.vhost_lock(name)
        lease = Onetime::Operations::SenderIdentityLease.new(lock, label: 'Domain vhost')
        return skip(domain, 'another change to this hostname is in progress') unless lease.acquire

        lease.protect do |guard|
          return skip(domain, 'stored domain moved or was removed') unless domain.still_stored_for_org?

          cleanup_vhost_after_lock(domain, name, evidence, apply: true, lease: guard)
        end
      end

      def cleanup_vhost_after_lock(domain, name, evidence, apply:, lease: nil)
        live    = fetch_live_vhost(name)
        verdict = live == :gone ? :gone : classify_live_vhost(live, ignore_resolving: evidence == :taken_over)
        status  = live.is_a?(Hash) ? live['status'] : nil

        unless apply
          logger.info 'Dry run: checked Approximated vhost status',
            chore: CHORE_NAME,
            domain: name,
            domain_extid: domain.extid,
            evidence: evidence,
            verdict: verdict,
            status: status,
            apx_hit: live.is_a?(Hash) ? live['apx_hit'] : nil,
            last_monitored_unix: live.is_a?(Hash) ? live['last_monitored_unix'] : nil
          return
        end

        unless [:idle, :gone].include?(verdict)
          logger.info 'Skipping: DNS has moved but Approximated does not report the vhost idle',
            chore: CHORE_NAME,
            domain: name,
            domain_extid: domain.extid,
            verdict: verdict,
            status: status
          return
        end

        lease&.check!
        delete_remote(name) if verdict == :idle
        lease&.check!
        clear_local_state(domain)

        logger.info 'Removed orphaned Approximated vhost',
          chore: CHORE_NAME,
          domain: name,
          domain_extid: domain.extid,
          remote: verdict == :gone ? 'already gone' : 'deleted'

        true
      end

      # @return [Hash, nil, Symbol] the vhost 'data', or :gone for a 404
      def fetch_live_vhost(name)
        res = paced { client.get_vhost_by_incoming_address(features.api_key, name) }
        return :gone if res.code == 404
        raise CleanupFailed, "vhost status check for #{name} returned #{res.code}" unless res.code == 200

        payload = res.parsed_response
        payload.is_a?(Hash) ? payload['data'] : nil
      rescue HTTParty::ResponseError => ex
        return :gone if not_found?(ex)

        raise CleanupFailed, "vhost status check for #{name} failed: #{ex.message}"
      end

      def delete_remote(name)
        res = paced { client.delete_vhost(features.api_key, name) }
        return if res.success? || res.code == 404

        raise CleanupFailed, "vhost delete for #{name} returned #{res.code}"
      rescue HTTParty::ResponseError => ex
        return if not_found?(ex)

        raise CleanupFailed, "vhost delete for #{name} failed: #{ex.message}"
      end

      # save_fields writes only the named fields (nil ones are HDEL'd), so a
      # record loaded at the start of a long batch cannot overwrite a
      # `verified` change VerifyDomain made in the meantime.
      def clear_local_state(domain)
        CLEARED_FIELDS.each { |field| domain.send(:"#{field}=", nil) }
        domain.updated = OT.now.to_i
        domain.save_fields(*CLEARED_FIELDS, :updated)
      end

      # Parsed here rather than through CustomDomain#parse_vhost, which maps
      # bad JSON to {} (indistinguishable from "no incoming_address") and
      # writes an error line on every call.
      #
      # @return [Hash, nil] nil when the content is not a JSON object
      def stored_vhost(domain)
        raw = domain.vhost
        return raw if raw.is_a?(Hash)

        parsed = JSON.parse(raw.to_s)
        parsed.is_a?(Hash) ? parsed : nil
      rescue JSON::ParserError, TypeError
        nil
      end

      def not_found?(error)
        error.message.to_s.include?(NOT_FOUND_TEXT)
      end

      # The housekeeping loop has no pacing of its own, so wait after every
      # API call, including a failed one.
      def paced
        yield
      ensure
        sleeper.call(@pause) if @pause.to_f.positive?
      end

      # IPAddr compares by value, so case and zero compression in an IPv6
      # literal do not matter, and "a.b.c.d/nn" becomes a range.
      #
      # @return [Array<IPAddr>] entries that do not parse are dropped
      def parse_networks(list)
        Array(list).filter_map do |entry|
          next entry if entry.is_a?(IPAddr)

          IPAddr.new(entry.to_s.strip)
        rescue IPAddr::Error
          nil
        end.uniq
      end

      # Same address family only: an IPv4 range says nothing about an IPv6
      # address, and IPAddr#include? across families is not reliable.
      def in_cluster?(networks, address)
        networks.any? { |network| network.family == address.family && network.include?(address) }
      end

      # @return [Boolean] whether every address of `inner` is inside `outer`
      def covers?(outer, inner)
        return false unless outer.family == inner.family

        range = inner.to_range
        outer.include?(range.first) && outer.include?(range.last)
      end

      def normalize_host(value)
        value.to_s.strip.downcase.chomp('.')
      end

      def warn_ignored_takeover(entry)
        return if @warned_ignored_takeover.include?(entry)

        @warned_ignored_takeover << entry
        logger.warn "Ignoring #{TAKEN_OVER_ENV} entry: it is neither proxy_host nor inside proxy_ip",
          chore: CHORE_NAME,
          entry: entry
      end

      def skip(domain, reason, level: :debug)
        logger.public_send(
          level,
          "Skipping: #{reason}",
          chore: CHORE_NAME,
          domain: domain.display_domain,
          domain_extid: domain.extid,
        )
        nil
      end

      # Only the literal `true` applies. Any other non-nil value ('false',
      # 'true', 1) is a dry run rather than a truthy accident.
      def apply?
        return @apply == true unless @apply.nil?

        ENV.fetch(APPLY_ENV, nil) == APPLY_VALUE
      end

      # Same key Strategy.for_config reads, without its passthrough default.
      def strategy_name
        OT.conf&.get('features.domains.validation_strategy', nil)
      end

      def client
        @client || Onetime::DomainValidation::ApproximatedClient
      end

      def features
        @features || Onetime::DomainValidation::Features
      end

      def resolver
        @resolver ||= DnsLookup.new
      end

      def sleeper
        @sleeper || Kernel.method(:sleep)
      end

      def logger
        Onetime.get_logger('Chores')
      end
    end
  end
end

Onetime::CustomDomain.chore :remove_orphaned_approximated_vhosts,
  Onetime::Chores::RemoveOrphanedApproximatedVhosts.new
