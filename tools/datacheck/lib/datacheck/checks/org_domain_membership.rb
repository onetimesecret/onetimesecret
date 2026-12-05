# tools/datacheck/lib/datacheck/checks/org_domain_membership.rb
#
# frozen_string_literal: true

require_relative '../check'

module Datacheck
  module Checks
    # Validates that every member of an organization's domain sorted set
    # has a matching org_id field pointing back to that organization.
    #
    # Detects phantom memberships where a domain was moved to another org
    # but the old sorted set was not cleaned up.
    #
    # Four categories of inconsistency:
    #
    #   PHANTOM  - Domain is in org's ZSET but its org_id is nil or points
    #              to a different organization
    #   ORPHAN   - Org ZSET member that doesn't exist as a domain object
    #   STALE    - Domain's org_id points to a non-existent organization
    #   MISSING  - Domain has org_id set but is NOT in the corresponding
    #              org's domains ZSET
    #
    # Unlike the other domain checks, this one does not skip class-level
    # names such as custom_domain:owners:object: it never did.
    #
    # Usage:
    #   bin/datacheck org-domain-membership [OPTIONS]
    class OrgDomainMembership < Check
      HELP = <<~HELP
        Usage: bin/datacheck org-domain-membership [OPTIONS]

        Validates that every member of an organization's domain sorted set
        has a matching org_id field pointing back to that organization.

        Categories:
          PHANTOM  Domain in org ZSET but org_id is nil/mismatched
          ORPHAN   Org ZSET member that doesn't exist as a domain
          STALE    Domain org_id points to a non-existent organization
          MISSING  Domain has org_id but not in corresponding ZSET

        Options:
          --redis-url=URL      Redis/Valkey URL (env: VALKEY_URL or REDIS_URL)
          --redis-db=N         Override database number
          --max-examples=N     Max examples per category (default: 20)
          --json               Output as JSON
          --help               Show this help
      HELP

      TITLE = 'Organization Domain Membership Validation Report'

      COUNTERS = {
        orgs_scanned: 'Organizations scanned:     ',
        zset_members_checked: 'ZSET members checked:      ',
        domains_scanned: 'Domain hashes scanned:     ',
        domains_with_org_id: 'Domains with org_id:       ',
      }.freeze

      CATEGORIES = [
        Category.new(
          key: :phantoms,
          label: 'PHANTOM',
          description: 'Domain in org ZSET but org_id is nil or mismatched',
          line: ->(e) do
            org_info = e[:actual_org_id] ? "actual=#{e[:actual_org_id]}" : 'actual=nil'
            "  #{e[:objid]} (#{e[:display_domain]})  zset=#{e[:zset_org_id]}  #{org_info}"
          end,
        ),
        Category.new(
          key: :orphans,
          label: 'ORPHAN',
          description: 'Org ZSET member that does not exist as a domain object',
          line: ->(e) { "  #{e[:objid]}  zset=#{e[:zset_org_id]}" },
        ),
        Category.new(
          key: :stale,
          label: 'STALE',
          description: 'Domain org_id points to a non-existent organization',
          line: ->(e) { "  #{e[:objid]} (#{e[:display_domain]})  org_id=#{e[:org_id]}" },
        ),
        Category.new(
          key: :missing,
          label: 'MISSING',
          description: 'Domain has org_id but is not in the corresponding org ZSET',
          line: ->(e) { "  #{e[:objid]} (#{e[:display_domain]})  org_id=#{e[:org_id]}" },
        ),
      ].freeze

      private

      def scan(redis)
        # Phase 1: Scan all organization:*:domains ZSETs for phantoms and orphans
        scan_org_domain_zsets(redis)

        # Phase 2: Scan all custom_domain:*:object hashes for stale org refs and missing ZSET entries
        scan_domain_hashes(redis)
      end

      # Phase 1: Walk every organization:*:domains ZSET.
      # For each member, check that the domain exists and its org_id
      # matches the organization key.
      def scan_org_domain_zsets(redis)
        cursor = '0'
        loop do
          cursor, keys = redis.scan(cursor, match: 'organization:*:domains', count: 100)

          keys.each do |zset_key|
            org_id = extract_org_id(zset_key)
            next unless org_id

            @stats[:orgs_scanned] += 1
            members                = redis.zrange(zset_key, 0, -1)

            members.each do |objid|
              @stats[:zset_members_checked] += 1
              domain_key                     = "custom_domain:#{objid}:object"

              # Check if domain hash exists at all
              unless redis.exists?(domain_key)
                @stats[:orphans] << { objid: objid, zset_org_id: org_id }
                next
              end

              # Check org_id field matches
              actual_org_id = redis.hget(domain_key, 'org_id')
              actual_org_id = unwrap_json_string(actual_org_id)

              if actual_org_id.nil? || actual_org_id.empty? || actual_org_id != org_id
                @stats[:phantoms] << {
                  objid: objid,
                  display_domain: unwrap_json_string(redis.hget(domain_key, 'display_domain')),
                  zset_org_id: org_id,
                  actual_org_id: actual_org_id,
                }
              end
            end
          end

          break if cursor == '0'
        end
      end

      # Phase 2: Walk every custom_domain:*:object hash.
      # For each domain with an org_id, verify the org exists and
      # the domain appears in the org's ZSET.
      def scan_domain_hashes(redis)
        cursor = '0'
        loop do
          cursor, keys = redis.scan(cursor, match: 'custom_domain:*:object', count: 200)

          keys.each do |domain_key|
            @stats[:domains_scanned] += 1

            org_id = redis.hget(domain_key, 'org_id')
            org_id = unwrap_json_string(org_id)
            next if org_id.nil? || org_id.empty?

            @stats[:domains_with_org_id] += 1

            objid = extract_domain_objid(domain_key)
            next unless objid

            display_domain = unwrap_json_string(redis.hget(domain_key, 'display_domain'))

            # Check if the referenced organization actually exists
            org_key = "organization:#{org_id}:object"
            unless redis.exists?(org_key)
              @stats[:stale] << { objid: objid, display_domain: display_domain, org_id: org_id }
              next
            end

            # Check if domain is in the org's ZSET
            zset_key = "organization:#{org_id}:domains"
            score    = redis.zscore(zset_key, objid)

            if score.nil?
              @stats[:missing] << { objid: objid, display_domain: display_domain, org_id: org_id }
            end
          end

          break if cursor == '0'
        end
      end
    end
  end
end
