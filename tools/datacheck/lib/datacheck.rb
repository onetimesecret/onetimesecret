# tools/datacheck/lib/datacheck.rb
#
# frozen_string_literal: true

require_relative 'datacheck/check'
require_relative 'datacheck/checks/display_domain_index'
require_relative 'datacheck/checks/org_domain_membership'
require_relative 'datacheck/checks/orphan_domain_zset_leaks'
require_relative 'datacheck/checks/phantom_receipts'
require_relative 'datacheck/cli'

# Read-only integrity checks of the Redis data Onetime Secret keeps. Each
# check connects with the redis gem alone, walks keys with SCAN, writes
# nothing, and reports what it found. None of them boots the application.
module Datacheck
end
