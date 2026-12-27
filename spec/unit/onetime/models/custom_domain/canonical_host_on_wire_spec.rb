# spec/unit/onetime/models/custom_domain/canonical_host_on_wire_spec.rb
#
# frozen_string_literal: true

# CustomDomain.canonical_host_on_wire: the canonical host a name is in its
# wire form, or nil. It is the exact arm of overlaps_canonical_domain? alone,
# over the full canonical set, for a record that exists already: the orphan
# adoption and the ASCII index audit ask it before a name is entered into
# ascii_display_domain_index.

require 'spec_helper'

# rubocop:disable RSpec/SpecFilePathFormat
RSpec.describe Onetime::CustomDomain, '.canonical_host_on_wire' do
  before do
    allow(OT).to receive(:conf).and_return(
      OT::Config.wrap({
        'site' => { 'host' => 'app.example.net' },
        'features' => { 'domains' => { 'default' => nil, 'link_domains' => ['short.example.com'] } },
      }),
    )
  end

  it 'names the canonical host a spelling is on the wire', :aggregate_failures do
    expect(described_class.canonical_host_on_wire("a\u00ADpp.example.net")).to eq('app.example.net')
    expect(described_class.canonical_host_on_wire('APP.example.net')).to eq('app.example.net')
    expect(described_class.canonical_host_on_wire("\uFF53hort.example.com")).to eq('short.example.com')
  end

  it 'is nil for a name under an anchor base domain, for an unrelated name and for a name with no wire form',
    :aggregate_failures do
    expect(described_class.canonical_host_on_wire('secrets.example.net')).to be_nil
    expect(described_class.canonical_host_on_wire('other-site.org')).to be_nil
    expect(described_class.canonical_host_on_wire("#{'ü' * 70}.com")).to be_nil
  end
end
# rubocop:enable RSpec/SpecFilePathFormat
