# tools/datacheck/lib/datacheck/checks/display_domain_index.rb
#
# frozen_string_literal: true

require_relative '../check'

module Datacheck
  module Checks
    # Validates that the custom_domain:display_domain_index hash index is
    # consistent with the actual domain objects in Redis.
    #
    # The display_domain_index hash is the primary lookup for incoming
    # requests (FQDN -> domain objid). Stale entries cause wrong domain
    # resolution.
    #
    # Three categories of inconsistency:
    #
    #   STALE    - Index entry points to a domain object that no longer exists
    #   MISMATCH - Index entry exists but the domain's display_domain field
    #              does not match the FQDN key in the index
    #   MISSING  - A domain object exists with a display_domain but has no
    #              corresponding entry in the display_domain_index index
    #
    # Usage:
    #   bin/datacheck display-domain-index [OPTIONS]
    class DisplayDomainIndex < Check
      HELP = <<~HELP
        Usage: bin/datacheck display-domain-index [OPTIONS]

        Validates the custom_domain:display_domain_index hash index against
        actual domain objects in Redis.

        Categories:
          STALE     Index entry points to a non-existent domain object
          MISMATCH  Index entry exists but display_domain field doesn't match
          MISSING   Domain has display_domain but no corresponding index entry

        Options:
          --redis-url=URL      Redis/Valkey URL (env: VALKEY_URL or REDIS_URL)
          --redis-db=N         Override database number
          --max-examples=N     Max examples per category (default: 20)
          --json               Output as JSON
          --help               Show this help
      HELP

      DISPLAY_DOMAINS_KEY = 'custom_domain:display_domain_index'

      TITLE = 'Display Domain Index Validation Report'

      COUNTERS = {
        index_entries_checked: 'Index entries checked:      ',
        domains_scanned: 'Domain objects scanned:     ',
        domains_with_display_domain: 'Domains with display_domain: ',
      }.freeze

      CATEGORIES = [
        Category.new(
          key: :stale,
          label: 'STALE',
          description: 'Index entry points to a domain object that no longer exists',
          line: ->(e) { "  #{e[:fqdn]}  objid=#{e[:objid]}" },
        ),
        Category.new(
          key: :mismatch,
          label: 'MISMATCH',
          description: 'Index entry exists but domain display_domain does not match',
          line: ->(e) { "  #{e[:fqdn]}  objid=#{e[:objid]}  actual=#{e[:actual_display_domain]}" },
        ),
        Category.new(
          key: :missing,
          label: 'MISSING',
          description: 'Domain has display_domain but no corresponding index entry',
          line: ->(e) do
            indexed = e[:indexed_to] ? "  indexed_to=#{e[:indexed_to]}" : ''
            "  #{e[:objid]} (#{e[:display_domain]})#{indexed}"
          end,
        ),
      ].freeze

      private

      def scan(redis)
        # Phase 1: Walk the display_domain_index index and verify each entry
        scan_display_domain_index_index(redis)

        # Phase 2: Walk all domain objects and check for missing index entries
        scan_domain_objects(redis)
      end

      # Phase 1: HGETALL custom_domain:display_domain_index.
      # For each (fqdn, objid), check:
      #   - The domain object exists
      #   - Its display_domain field matches the fqdn key
      def scan_display_domain_index_index(redis)
        cursor = '0'
        loop do
          cursor, entries = redis.hscan(DISPLAY_DOMAINS_KEY, cursor, count: 100)

          entries.each do |fqdn, objid|
            @stats[:index_entries_checked] += 1

            objid      = unwrap_json_string(objid) || objid
            domain_key = "custom_domain:#{objid}:object"

            # Check if domain object exists
            unless redis.exists?(domain_key)
              @stats[:stale] << { fqdn: fqdn, objid: objid }
              next
            end

            # Check display_domain field matches the index key
            actual_display_domain = redis.hget(domain_key, 'display_domain')
            actual_display_domain = unwrap_json_string(actual_display_domain)

            if actual_display_domain.nil? || actual_display_domain.downcase != fqdn.downcase
              @stats[:mismatch] << {
                fqdn: fqdn,
                objid: objid,
                actual_display_domain: actual_display_domain,
              }
            end
          end

          break if cursor == '0'
        end
      end

      # Phase 2: Walk every custom_domain:*:object hash.
      # For each domain with a display_domain, check it has a corresponding
      # entry in the display_domain_index index.
      def scan_domain_objects(redis)
        cursor = '0'
        loop do
          cursor, keys = redis.scan(cursor, match: 'custom_domain:*:object', count: 200)

          keys.each do |domain_key|
            @stats[:domains_scanned] += 1

            display_domain = redis.hget(domain_key, 'display_domain')
            display_domain = unwrap_json_string(display_domain)
            next if display_domain.nil? || display_domain.empty?

            @stats[:domains_with_display_domain] += 1

            # Filter out class-level keys like "display_domain_index", "owners", "instances"
            objid = extract_domain_objid(domain_key, skip_class_keys: true)
            next unless objid

            # Check if this domain has a corresponding index entry
            indexed_objid = redis.hget(DISPLAY_DOMAINS_KEY, display_domain.downcase)
            indexed_objid = unwrap_json_string(indexed_objid) || indexed_objid

            if indexed_objid.nil?
              @stats[:missing] << { objid: objid, display_domain: display_domain }
            elsif indexed_objid != objid
              # Index points to a different domain for this display_domain
              @stats[:missing] << {
                objid: objid,
                display_domain: display_domain,
                indexed_to: indexed_objid,
              }
            end
          end

          break if cursor == '0'
        end
      end
    end
  end
end
