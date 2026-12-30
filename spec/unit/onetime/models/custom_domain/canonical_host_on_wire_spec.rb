# spec/unit/onetime/models/custom_domain/canonical_host_on_wire_spec.rb
#
# frozen_string_literal: true

# The rule for a record that exists already (CustomDomain.own_name_conflict):
# why its name may not be entered into ascii_display_domain_index. The orphan
# adoption and the ASCII index audit ask it. A new record meets
# overlaps_canonical_domain?, which refuses more.
#
# - canonical_host_on_wire: the name is a canonical host, or the www name of
#   an anchor's base domain, in its wire form. DomainStrategy classifies both
#   as canonical before it looks a custom domain up.
# - anchor_reached_on_wire_only: the name is under an anchor's base domain on
#   the wire and not as it is written. A record that is under it as written
#   can predate the base-domain arm and is left alone.

require 'spec_helper'

# rubocop:disable RSpec/SpecFilePathFormat
RSpec.describe Onetime::CustomDomain, 'names that are the install\'s own on the wire' do
  let(:site_host) { 'app.example.net' }

  before do
    allow(OT).to receive(:conf).and_return(
      OT::Config.wrap({
        'site' => { 'host' => site_host },
        'features' => { 'domains' => { 'default' => nil, 'link_domains' => ['short.example.com'] } },
      }),
    )
  end

  describe '.canonical_host_on_wire' do
    it 'names the canonical host a spelling is on the wire', :aggregate_failures do
      expect(described_class.canonical_host_on_wire("a\u00ADpp.example.net")).to eq('app.example.net')
      expect(described_class.canonical_host_on_wire('APP.example.net')).to eq('app.example.net')
      expect(described_class.canonical_host_on_wire("\uFF53hort.example.com")).to eq('short.example.com')
    end

    it 'names the www name of an anchor\'s base domain, in any spelling', :aggregate_failures do
      expect(described_class.canonical_host_on_wire('www.example.net')).to eq('www.example.net')
      expect(described_class.canonical_host_on_wire("www.exam\u00ADple.net")).to eq('www.example.net')
    end

    it 'is nil for the www name of a link pool member\'s base domain' do
      expect(described_class.canonical_host_on_wire('www.example.com')).to be_nil
    end

    it 'is nil for a name under an anchor base domain, for an unrelated name and for a name with no wire form',
      :aggregate_failures do
      expect(described_class.canonical_host_on_wire('secrets.example.net')).to be_nil
      expect(described_class.canonical_host_on_wire('other-site.org')).to be_nil
      expect(described_class.canonical_host_on_wire("#{'ü' * 70}.com")).to be_nil
    end
  end

  describe '.own_name_conflict' do
    it 'gives the reason for a canonical host and for the www name', :aggregate_failures do
      expect(described_class.own_name_conflict("a\u00ADpp.example.net"))
        .to eq("app.example.net is one of this install's own hosts")
      expect(described_class.own_name_conflict('www.example.net'))
        .to eq("www.example.net is one of this install's own hosts")
    end

    it 'gives the reason for a name that is under an anchor\'s base domain on the wire only' do
      expect(described_class.own_name_conflict("eu.exam\u00ADple.net")).to eq(
        "eu.example.net is under the base domain of this install's own host app.example.net " \
        'in DNS, and not as the record is written',
      )
    end

    it 'is nil for a name under an anchor\'s base domain as it is written' do
      expect(described_class.own_name_conflict('eu.example.net')).to be_nil
    end

    it 'is nil for a mapped spelling under a link pool member\'s base domain' do
      expect(described_class.own_name_conflict("eu.exam\u00ADple.com")).to be_nil
    end

    it 'is nil for an unrelated name, also in a mapped spelling', :aggregate_failures do
      expect(described_class.own_name_conflict('other-site.org')).to be_nil
      expect(described_class.own_name_conflict("\uFF4Fther-site.org")).to be_nil
    end

    context 'with an anchor configured in A-labels' do
      let(:site_host) { 'app.xn--bcher-kva.de' }

      it 'gives the reason for the Unicode spelling of a name under its base domain' do
        expect(described_class.own_name_conflict('eu.bücher.de')).to eq(
          "eu.xn--bcher-kva.de is under the base domain of this install's own host app.xn--bcher-kva.de " \
          'in DNS, and not as the record is written',
        )
      end

      it 'is nil for the A-label spelling of that name' do
        expect(described_class.own_name_conflict('eu.xn--bcher-kva.de')).to be_nil
      end
    end
  end
end
# rubocop:enable RSpec/SpecFilePathFormat
