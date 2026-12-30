# apps/web/auth/spec/unit/account_wide_routes_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'auth/restrict_to'
require 'auth/account_wide_routes'

# RestrictTo::UNGATED_ROUTES is checked against the mounted routes by the
# coverage specs in integration/full and integration/oauth, so a new
# account-scoped route fails there first and then here.
RSpec.describe Auth::AccountWideRoutes do
  it 'puts every account-scoped route in exactly one list', :aggregate_failures do
    expect(described_class::ROUTES & described_class::OTHER_ROUTES).to eq([])
    expect(described_class::ROUTES + described_class::OTHER_ROUTES).to match_array(Auth::RestrictTo::UNGATED_ROUTES.uniq)
  end
end
