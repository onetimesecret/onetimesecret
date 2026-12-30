# lib/onetime/jobs/scheduled/maintenance/participation_gc_job.rb
#
# frozen_string_literal: true

require_relative '../../maintenance_job'

module Onetime
  module Jobs
    module Scheduled
      module Maintenance
        # Garbage-collects stale members from per-instance participation
        # sorted sets: organization:*:members, organization:*:domains,
        # organization:*:receipts, custom_domain:*:receipts.
        #
        # Also handles expired OrganizationMembership records in
        # organization:*:pending_invitations.
        #
        # Oneshot candidate: daily cron, no app-state coupling.
        #
        # Configuration:
        #   jobs.maintenance.participation_gc.enabled: true
        #   jobs.maintenance.participation_gc.cron: '0 5 * * *'
        #   jobs.maintenance.participation_gc.batch_size: 500
        #   jobs.maintenance.participation_gc.auto_repair: false
        #
        class ParticipationGCJob < MaintenanceJob
          JOB_KEY = 'participation_gc'

          INVITATION_PATTERN = 'organization:*:pending_invitations'

          # Maximum consecutive errors before aborting a key scan.
          # Repeated failures likely indicate a systematic issue
          # (e.g., schema change, Redis connectivity) rather than
          # isolated bad records.
          MAX_CONSECUTIVE_ERRORS = 5

          class << self
            def schedule(scheduler)
              return unless job_enabled?(JOB_KEY)

              cron_pattern = job_cron(JOB_KEY)
              scheduler_logger.info "[ParticipationGCJob] Scheduling with cron: #{cron_pattern}"

              cron(scheduler, cron_pattern) do
                with_stats('ParticipationGCJob') do |report|
                  gc_participations(report)
                end
              end
            end

            private

            def gc_participations(report)
              redis  = Familia.dbclient
              repair = auto_repair?(JOB_KEY)
              limit  = batch_size(JOB_KEY)

              participation_report = {}

              MaintenanceJob::PARTICIPATION_PATTERNS.each do |pattern|
                participation_report[pattern] = gc_pattern(redis, pattern, repair, limit)
              end

              invitation_report = gc_pending_invitations(redis, repair, limit)
              ownership_report  = gc_orphan_owners(redis, repair, limit)

              report[:participation] = participation_report
              report[:invitations]   = invitation_report
              report[:org_ownership] = ownership_report
              report[:auto_repair]   = repair
            end

            # GC stale members from sorted sets matching a glob pattern
            def gc_pattern(redis, pattern, repair, limit)
              member_prefix = participation_member_prefix(pattern)
              total_stale   = 0
              total_removed = 0
              keys_scanned  = 0

              redis.scan_each(match: pattern, count: MaintenanceJob::SCAN_COUNT) do |key|
                keys_scanned += 1
                stale_members = []

                zscan_each(redis, key) do |member|
                  redis_key = backing_key(member_prefix, member_identifier(member))
                  stale_members << member unless redis.exists?(redis_key)
                  break if stale_members.size >= limit
                end

                total_stale += stale_members.size

                if repair && stale_members.any?
                  redis.zrem(key, stale_members)
                  total_removed += stale_members.size
                end
              end

              { keys_scanned: keys_scanned, stale: total_stale, removed: total_removed }
            end

            # GC expired or orphaned pending invitations
            def gc_pending_invitations(redis, repair, limit)
              expired            = 0
              orphaned           = 0
              removed            = 0
              keys_scanned       = 0
              errors             = 0
              consecutive_errors = 0

              redis.scan_each(match: INVITATION_PATTERN, count: MaintenanceJob::SCAN_COUNT) do |key|
                keys_scanned += 1
                stale_members = []

                zscan_each(redis, key) do |member|
                  membership_id  = member_identifier(member)
                  membership_key = backing_key('org_membership', membership_id)

                  unless redis.exists?(membership_key)
                    orphaned          += 1
                    stale_members << member
                    consecutive_errors = 0
                    next
                  end

                  # Check if the membership record is expired
                  begin
                    membership         = Onetime::OrganizationMembership.load(membership_id)
                    # delete_expired! is false for one that was resent since the load.
                    if membership&.expired? && (!repair || membership.delete_expired!)
                      expired += 1
                      stale_members << member
                    end
                    consecutive_errors = 0
                  rescue StandardError => ex
                    errors             += 1
                    consecutive_errors += 1
                    scheduler_logger.warn "[ParticipationGCJob] Error checking membership #{membership_id}: #{ex.message}"
                    if consecutive_errors >= MAX_CONSECUTIVE_ERRORS
                      scheduler_logger.error "[ParticipationGCJob] #{consecutive_errors} consecutive errors — aborting key #{key}"
                      break
                    end
                  end

                  break if stale_members.size >= limit
                end

                if repair && stale_members.any?
                  # Remove orphaned entries (expired ones already cleaned up via delete_expired!)
                  orphaned_members = stale_members.reject do |m|
                    redis.exists?(backing_key('org_membership', member_identifier(m)))
                  end
                  redis.zrem(key, orphaned_members) if orphaned_members.any?
                  removed         += stale_members.size
                end
              end

              { keys_scanned: keys_scanned, expired: expired, orphaned: orphaned, removed: removed, errors: errors }
            end

            # GC organizations with orphan owner_id (pointing to deleted customer).
            # When auto_repair is enabled, promotes a member with role:'owner' if available.
            #
            # This addresses the data corruption where org.owner_id references a
            # deleted customer, causing billing permission failures.
            def gc_orphan_owners(redis, repair, limit)
              orgs_scanned     = 0
              orphans_found    = 0
              owners_promoted  = 0
              promotion_failed = 0
              errors           = 0

              redis.scan_each(match: model_scan_pattern('organization'), count: MaintenanceJob::SCAN_COUNT) do |key|
                orgs_scanned += 1
                break if orphans_found >= limit

                begin
                  owner_id = parse_redis_value(redis.hget(key, 'owner_id'))
                  next if owner_id.nil? || owner_id.empty?

                  # Check if owner customer exists
                  next if redis.exists?(backing_key('customer', owner_id))

                  orphans_found += 1
                  org_objid      = extract_identifier('organization', key)

                  scheduler_logger.warn "[ParticipationGCJob] Orphan owner_id in org #{org_objid}: #{owner_id}"

                  next unless repair

                  # Try to promote a member with role:'owner'
                  promoted = promote_owner_for_org(redis, org_objid, key)
                  if promoted
                    owners_promoted += 1
                    scheduler_logger.info "[ParticipationGCJob] Promoted #{promoted} as owner of #{org_objid}"
                  else
                    promotion_failed += 1
                    scheduler_logger.warn "[ParticipationGCJob] No eligible owner candidate for #{org_objid}"
                  end
                rescue StandardError => ex
                  errors += 1
                  scheduler_logger.error "[ParticipationGCJob] Error checking org ownership: #{ex.message}"
                end
              end

              {
                orgs_scanned: orgs_scanned,
                orphans_found: orphans_found,
                owners_promoted: owners_promoted,
                promotion_failed: promotion_failed,
                errors: errors,
              }
            end

            # Find a member with role:'owner' in their membership record and promote them.
            # Returns the new owner's custid on success, nil on failure.
            def promote_owner_for_org(redis, org_objid, org_key)
              members_key = "organization:#{org_objid}:members"

              zscan_each(redis, members_key) do |member_id|
                # Check if this customer exists
                next unless redis.exists?(backing_key('customer', member_id))

                # Check membership role (Familia stores values as JSON)
                membership_key = "org_membership:organization:#{org_objid}:customer:#{member_id}:org_membership:object"
                role           = parse_redis_value(redis.hget(membership_key, 'role'))
                next unless role == 'owner'

                # Promote this member
                redis.hset(org_key, 'owner_id', Familia::JsonSerializer.dump(member_id))
                return member_id
              end

              nil
            end
          end
        end
      end
    end
  end
end
