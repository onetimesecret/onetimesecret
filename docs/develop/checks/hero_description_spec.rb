# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../apps/api/domains/logic/domains/update_domain_brand'
require_relative '../../../apps/web/core/views/serializers'

# D047. In-memory transformation only. No request or persistence.
RSpec.describe 'Tenant logo description for the hero' do
  [
    [' Acme ', 'Acme'],
    ['   ', ''],
    ["\u00a0", "\u00a0"],
  ].each do |input, expected|
    it "passes #{input.codepoints.inspect} through text cleanup and the branding hash" do
      operation = DomainsAPI::Logic::Domains::UpdateDomainBrand.allocate
      operation.instance_variable_set(:@brand_settings, { 'description' => input })
      operation.send(:sanitize_text_fields)
      expect(operation.brand_settings.fetch('description')).to eq(expected)

      brand = double('synthetic brand', hgetall: operation.brand_settings.dup)
      domain = double('synthetic domain', brand: brand)
      output = Core::Views::DomainSerializer.send(:build_branding_hash, domain)
      expect(output.fetch('description')).to eq(expected)
    end
  end
end
