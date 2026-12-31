# apps/web/auth/spec/integration/full/address_change_ends_mailed_links_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# A link that was emailed to an address stops working once the account has
# another one (Auth::Operations::RetireMailedKeys). Real migrated schema, real
# customer records, and the public routes where a link is asked for or used.
#
# RUN:
#   tests/lanes/run full-sqlite \
#     --only apps/web/auth/spec/integration/full/address_change_ends_mailed_links_spec.rb
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/shared_examples/address_change_ends_mailed_links_examples'

RSpec.describe 'An address change ends the links mailed before it', type: :integration do
  before(:all) { boot_onetime_app }

  include_examples 'an address change ends the mailed links'
end
