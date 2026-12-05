# tools/datacheck/test/support/fixtures.rb
#
# frozen_string_literal: true

require 'json'

module Datacheck
  # Seed data for the checks, in the key shapes Familia v2 writes: hash
  # fields and participation members JSON-encoded ("\"abc\""), sorted set
  # members bare. A few values are written bare on purpose, as older records
  # are, to exercise the checks' fallback for values that are not JSON.
  #
  # DIRTY puts every category each check reports into one database, plus the
  # edge cases where the checks differ on purpose (class-level keys, keys
  # with extra segments). CLEAN is consistent for all four checks.
  module Fixtures
    extend self

    def j(value)
      value.to_json
    end

    # Writes the dirty dataset. The comments name what each record is for:
    # check (category).
    def seed_dirty(redis)
      seed_orgs(redis, %w[org_a org_b])

      index = 'custom_domain:display_domain_index'

      # Consistent everywhere.
      domain(redis, 'dom_ok', display_domain: j('ok.example.com'), org_id: j('org_a'))
      redis.hset(index, 'ok.example.com', j('dom_ok'))
      # Consistent, with every value stored bare rather than JSON-encoded.
      domain(redis, 'dom_raw', display_domain: 'raw.example.com', org_id: 'org_b')
      redis.hset(index, 'raw.example.com', 'dom_raw')
      # Consistent: the index key is lower case, the field is not.
      domain(redis, 'dom_mixed', display_domain: j('Mixed.Example.com'), org_id: j('org_a'))
      redis.hset(index, 'mixed.example.com', j('dom_mixed'))

      # display-domain-index (MISMATCH and MISSING): renamed, index not updated.
      domain(redis, 'dom_renamed', display_domain: j('new.example.com'), org_id: j('org_a'))
      redis.hset(index, 'old.example.com', j('dom_renamed'))
      # display-domain-index (MISMATCH, actual nil): no display_domain field.
      domain(redis, 'dom_blank', org_id: j('org_a'))
      redis.hset(index, 'blank.example.com', j('dom_blank'))
      # display-domain-index (STALE): index entry for a deleted domain.
      redis.hset(index, 'stale.example.com', j('dom_gone'))
      # display-domain-index (MISSING): never indexed.
      domain(redis, 'dom_unindexed', display_domain: j('unindexed.example.com'), org_id: j('org_b'))
      # display-domain-index (MISSING, indexed_to): the FQDN indexes another domain.
      domain(redis, 'dom_dupe', display_domain: j('ok.example.com'), org_id: j('org_b'))

      # org-domain-membership (PHANTOM): moved to org_b, still listed by org_a.
      domain(redis, 'dom_moved', display_domain: j('moved.example.com'), org_id: j('org_b'))
      redis.hset(index, 'moved.example.com', j('dom_moved'))
      # org-domain-membership (PHANTOM, actual nil) and
      # orphan-domain-zset-leaks (LEAKED): org_id is JSON null.
      domain(redis, 'dom_nilorg', display_domain: j('nilorg.example.com'), org_id: 'null')
      redis.hset(index, 'nilorg.example.com', j('dom_nilorg'))
      # org-domain-membership (PHANTOM, actual empty) and
      # orphan-domain-zset-leaks (LEAKED): org_id is an empty string.
      domain(redis, 'dom_emptyorg', display_domain: j('emptyorg.example.com'), org_id: j(''))
      redis.hset(index, 'emptyorg.example.com', j('dom_emptyorg'))
      # org-domain-membership (STALE): the organization was deleted.
      domain(redis, 'dom_stale_org', display_domain: j('staleorg.example.com'), org_id: j('org_gone'))
      redis.hset(index, 'staleorg.example.com', j('dom_stale_org'))
      # org-domain-membership (MISSING): org_a does not list it.
      domain(redis, 'dom_unlisted', display_domain: j('unlisted.example.com'), org_id: j('org_a'))
      redis.hset(index, 'unlisted.example.com', j('dom_unlisted'))
      # orphan-domain-zset-leaks: unowned and listed nowhere, so not leaked.
      domain(redis, 'dom_free', display_domain: j('free.example.com'))
      redis.hset(index, 'free.example.com', j('dom_free'))
      # A class-level name in the objid position. display-domain-index and
      # orphan-domain-zset-leaks skip it; org-domain-membership does not, and
      # reports it MISSING.
      redis.hset('custom_domain:owners:object', 'display_domain', j('owners.example.com'), 'org_id', j('org_a'))

      # dom_ghost is org-domain-membership (ORPHAN): it has no domain object.
      members(
        redis,
        'organization:org_a:domains',
        %w[dom_ok dom_mixed dom_renamed dom_blank dom_moved dom_nilorg dom_ghost],
      )
      members(
        redis,
        'organization:org_b:domains',
        %w[dom_raw dom_unindexed dom_dupe dom_moved dom_emptyorg],
      )
      # A key with an extra segment: SCAN matches it, the org id pattern does
      # not. orphan-domain-zset-leaks counts it, org-domain-membership skips it.
      redis.zadd('organization:legacy:v1:domains', 1, 'dom_nilorg')

      seed_dirty_receipts(redis)
    end

    def seed_dirty_receipts(redis)
      ok_set  = 'custom_domain:dom_ok:receipts'
      raw_set = 'custom_domain:dom_raw:receipts'

      # Consistent: JSON-encoded participations, plus one that is not a
      # domain set and is ignored.
      receipt(redis, 'rcpt_ok', domain_id: j('dom_ok'))
      redis.sadd('receipt:rcpt_ok:participations', [j(ok_set), j('organization:org_a:receipts')])
      # Consistent: bare domain_id and bare participations member.
      receipt(redis, 'rcpt_raw', domain_id: 'dom_raw')
      redis.sadd('receipt:rcpt_raw:participations', [raw_set])
      # Consistent: no domain at all; its only participation is not a domain set.
      receipt(redis, 'rcpt_plain', secret_ttl: '3600')
      redis.sadd('receipt:rcpt_plain:participations', [j('organization:org_a:receipts')])
      # PHANTOM: in dom_ok's set, domain_id says dom_raw.
      receipt(redis, 'rcpt_wrong', domain_id: j('dom_raw'))
      redis.sadd('receipt:rcpt_wrong:participations', [j(ok_set), j(raw_set)])
      # PHANTOM, actual nil: in dom_ok's set, no domain_id.
      receipt(redis, 'rcpt_nil', secret_ttl: '3600')
      redis.sadd('receipt:rcpt_nil:participations', [j(ok_set)])
      # STALE: domain_id names a deleted domain.
      receipt(redis, 'rcpt_stale', domain_id: j('dom_gone'))
      # MISSING: domain_id is dom_ok, dom_ok's set does not list it.
      receipt(redis, 'rcpt_unlisted', domain_id: j('dom_ok'))
      # DRIFT_EXTRA: participations name dom_ok's set, which does not list it.
      receipt(redis, 'rcpt_extra', domain_id: j('dom_raw'))
      redis.sadd('receipt:rcpt_extra:participations', [j(raw_set), j(ok_set)])
      # DRIFT_GONE: listed by dom_ok's set, no participations at all.
      receipt(redis, 'rcpt_noparts', domain_id: j('dom_ok'))

      # rcpt_ghost is ORPHAN: it has no receipt object.
      members(redis, ok_set, %w[rcpt_ok rcpt_wrong rcpt_nil rcpt_ghost rcpt_noparts])
      members(redis, raw_set, %w[rcpt_raw rcpt_wrong rcpt_extra])
      # A key with an extra segment: Phase 1 skips it, the participations
      # check does not, and reports DRIFT_GONE with no domain id.
      redis.zadd('custom_domain:legacy:v1:receipts', 1, 'rcpt_ok')
    end

    # Consistent for all four checks. It has one unowned domain listed
    # nowhere, so orphan-domain-zset-leaks reaches its ZSET scan.
    def seed_clean(redis)
      seed_orgs(redis, %w[org_c])
      index = 'custom_domain:display_domain_index'

      domain(redis, 'dom_c1', display_domain: j('c1.example.com'), org_id: j('org_c'))
      domain(redis, 'dom_c2', display_domain: 'c2.example.com', org_id: 'org_c')
      domain(redis, 'dom_cfree', display_domain: j('cfree.example.com'))
      redis.hset(index, 'c1.example.com', j('dom_c1'), 'c2.example.com', 'dom_c2', 'cfree.example.com', j('dom_cfree'))
      members(redis, 'organization:org_c:domains', %w[dom_c1 dom_c2])

      receipt(redis, 'rcpt_c1', domain_id: j('dom_c1'))
      redis.sadd('receipt:rcpt_c1:participations', [j('custom_domain:dom_c1:receipts')])
      receipt(redis, 'rcpt_c2', domain_id: 'dom_c2')
      redis.sadd('receipt:rcpt_c2:participations', ['custom_domain:dom_c2:receipts'])
      receipt(redis, 'rcpt_c3', secret_ttl: '3600')
      redis.zadd('custom_domain:dom_c1:receipts', 1, 'rcpt_c1')
      redis.zadd('custom_domain:dom_c2:receipts', 1, 'rcpt_c2')
    end

    # A sorted set scored by position, as the application scores by time.
    def members(redis, key, ids)
      redis.zadd(key, ids.each_with_index.map { |id, i| [i + 1, id] })
    end

    def seed_orgs(redis, ids)
      ids.each { |id| redis.hset("organization:#{id}:object", 'objid', j(id)) }
    end

    def domain(redis, objid, **fields)
      redis.hset("custom_domain:#{objid}:object", 'objid', j(objid), *fields.flat_map { |k, v| [k.to_s, v] })
    end

    def receipt(redis, objid, **fields)
      redis.hset("receipt:#{objid}:object", 'objid', j(objid), *fields.flat_map { |k, v| [k.to_s, v] })
    end
  end
end
