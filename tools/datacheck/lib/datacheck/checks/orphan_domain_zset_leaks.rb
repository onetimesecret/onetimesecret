# tools/datacheck/lib/datacheck/checks/orphan_domain_zset_leaks.rb
#
# frozen_string_literal: true

require_relative '../check'

module Datacheck
  module Checks
    # Detects domains with nil org_id that still appear in organization
    # domain sorted sets.
    #
    # This is a targeted consistency check: if a domain has nil org_id,
    # it should NOT appear in ANY organization:*:domains ZSET. If it does,
    # the domain looks owned from the org side but acts unowned from the
    # domain side -- a split-brain state.
    #
    # Categories:
    #
    #   LEAKED   - Domain has nil/empty org_id but appears in at least one
    #              organization's domains ZSET
    #
    # Usage:
    #   bin/datacheck orphan-domain-zset-leaks [OPTIONS]
    class OrphanDomainZsetLeaks < Check
      HELP = <<~HELP
        Usage: bin/datacheck orphan-domain-zset-leaks [OPTIONS]

        Detects domains with nil org_id that still appear in organization
        domain sorted sets (split-brain state).

        Categories:
          LEAKED  Orphaned domain (nil org_id) found in an org domains ZSET

        Options:
          --redis-url=URL      Redis/Valkey URL (env: VALKEY_URL or REDIS_URL)
          --redis-db=N         Override database number
          --max-examples=N     Max examples per category (default: 20)
          --json               Output as JSON
          --help               Show this help
      HELP

      TITLE = 'Orphan Domain ZSET Leak Detection Report'

      COUNTERS = {
        domains_scanned: 'Domains scanned:          ',
        orphaned_domains: 'Orphaned domains found:   ',
        org_zsets_checked: 'Org ZSET keys checked:    ',
      }.freeze

      CATEGORIES = [
        Category.new(
          key: :leaked,
          label: 'LEAKED',
          description: 'Orphaned domain (nil org_id) found in an organization domains ZSET',
          line: ->(e) { "  #{e[:objid]} (#{e[:display_domain]})  in #{e[:zset_key]}" },
        ),
      ].freeze

      RESULT_NOUN = 'leaked orphans'

      private

      def scan(redis)
        # Step 1: Find all domains with nil/empty org_id
        orphan_objids = find_orphaned_domains(redis)

        # Step 2: Scan all org domain ZSETs for leaked orphans
        check_org_zsets_for_orphans(redis, orphan_objids)
      end

      def find_orphaned_domains(redis)
        orphans = {}
        cursor  = '0'
        loop do
          cursor, keys = redis.scan(cursor, match: 'custom_domain:*:object', count: 200)

          keys.each do |domain_key|
            @stats[:domains_scanned] += 1

            objid = extract_domain_objid(domain_key, skip_class_keys: true)
            next unless objid

            org_id = redis.hget(domain_key, 'org_id')
            org_id = unwrap_json_string(org_id)

            if org_id.nil? || org_id.empty?
              @stats[:orphaned_domains] += 1
              display_domain             = unwrap_json_string(redis.hget(domain_key, 'display_domain'))
              orphans[objid]             = display_domain
            end
          end

          break if cursor == '0'
        end
        orphans
      end

      def check_org_zsets_for_orphans(redis, orphan_objids)
        return if orphan_objids.empty?

        cursor = '0'
        loop do
          cursor, keys = redis.scan(cursor, match: 'organization:*:domains', count: 100)

          keys.each do |zset_key|
            @stats[:org_zsets_checked] += 1
            org_id                      = extract_org_id(zset_key)
            next unless org_id

            members = redis.zrange(zset_key, 0, -1)
            members.each do |member_objid|
              next unless orphan_objids.key?(member_objid)

              @stats[:leaked] << {
                objid: member_objid,
                display_domain: orphan_objids[member_objid],
                org_id: org_id,
                zset_key: zset_key,
              }
            end
          end

          break if cursor == '0'
        end
      end
    end
  end
end
