# try/jobs/data_consistency_audit_job_try.rb
#
# frozen_string_literal: true

# Tests the DataConsistencyAuditJob scheduled maintenance job.
#
# Covers:
#   - audit_hash_index detects stale index entries
#   - audit_hash_index handles empty indexes
#   - Array() wrapper handles nil, string, and array from zrandmember
#   - JOB_KEY constant

require_relative '../support/test_helpers'

OT.boot! :test, false

require_relative '../../lib/onetime/jobs/scheduled/maintenance/data_consistency_audit_job'

@job = Onetime::Jobs::Scheduled::Maintenance::DataConsistencyAuditJob

def call_private(method, *args, &block)
  @job.send(method, *args, &block)
end

@cleanup_keys = []
@redis = Familia.dbclient

# TRYOUTS

## JOB_KEY is data_audit
@job::JOB_KEY
#=> 'data_audit'

## audit_hash_index reports zero stale for empty index
empty_index = "audit_test_index:#{SecureRandom.hex(4)}"
@cleanup_keys << empty_index
result = call_private(:audit_hash_index, @redis, empty_index, 'test', 100)
result[:total]
#=> 0

## audit_hash_index detects stale index entries
@audit_index_key = "audit_test_idx:#{SecureRandom.hex(4)}"
@audit_target_prefix = "audit_test_obj_#{SecureRandom.hex(4)}"
@cleanup_keys << @audit_index_key

# Add valid entry: index points to an existing object (Familia stores at prefix:id:object)
valid_objid = "obj_#{SecureRandom.hex(4)}"
valid_obj_key = "#{@audit_target_prefix}:#{valid_objid}:object"
@cleanup_keys << valid_obj_key
@redis.hset(valid_obj_key, 'objid', valid_objid)
@redis.hset(@audit_index_key, 'valid@example.com', valid_objid)

# Add stale entry: index points to a non-existent object
@redis.hset(@audit_index_key, 'stale@example.com', 'nonexistent_objid')

result = call_private(:audit_hash_index, @redis, @audit_index_key, @audit_target_prefix, 100)
[result[:total], result[:stale]]
#=> [2, 1]

## audit_hash_index sampled count matches entries checked
result = call_private(:audit_hash_index, @redis, @audit_index_key, @audit_target_prefix, 100)
result[:sampled]
#=> 2

## participation_member_prefix maps correctly (inherited from base class)
call_private(:participation_member_prefix, 'custom_domain:*:receipts')
#=> 'receipt'

## Array() wrapper handles nil from zrandmember on empty set
Array(nil).compact.uniq
#=> []

## Array() wrapper handles single string from zrandmember
Array("single_member").compact.uniq
#=> ["single_member"]

## Array() wrapper handles array from zrandmember
Array(["member1", "member2"]).compact.uniq
#=> ["member1", "member2"]

## Array() wrapper with compact removes nil entries
Array([nil, "member1", nil]).compact.uniq
#=> ["member1"]

## audit_hash_index does not count a JSON-quoted entry with a live record as stale
quoted_index = "audit_test_idx:#{SecureRandom.hex(4)}"
quoted_objid = "obj_#{SecureRandom.hex(4)}"
quoted_obj_key = "#{@audit_target_prefix}:#{quoted_objid}:object"
@cleanup_keys.push(quoted_index, quoted_obj_key)
@redis.hset(quoted_obj_key, 'objid', quoted_objid)
@redis.hset(quoted_index, 'quoted@example.com', "\"#{quoted_objid}\"")
call_private(:audit_hash_index, @redis, quoted_index, @audit_target_prefix, 100)[:stale]
#=> 0

## audit_model reads a JSON-quoted member as the record it names
AuditModelStub = Struct.new(:instances) unless defined?(AuditModelStub)
quoted_instances = Familia::SortedSet.new("audit_test_instances:#{SecureRandom.hex(4)}")
quoted_objid = "obj_#{SecureRandom.hex(4)}"
quoted_obj_key = "#{@audit_target_prefix}:#{quoted_objid}:object"
@cleanup_keys.push(quoted_instances.dbkey, quoted_obj_key)
@redis.hset(quoted_obj_key, 'objid', quoted_objid)
@redis.zadd(quoted_instances.dbkey, 1.0, "\"#{quoted_objid}\"")
result = call_private(:audit_model, @redis, AuditModelStub.new(quoted_instances), @audit_target_prefix, 10)
[result[:phantoms_found], result[:objid_mismatches]]
#=> [0, 0]

# TEARDOWN

@cleanup_keys.each do |key|
  Familia.dbclient.del(key)
end
