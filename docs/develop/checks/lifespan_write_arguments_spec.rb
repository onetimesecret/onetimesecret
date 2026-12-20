# frozen_string_literal: true

require 'spec_helper'

# Exercise the actual field assignments without invoking a database or mail.
# The companion lifespan_types_spec.rb checks real reloaded model values.
RSpec.describe Onetime::Receipt, 'lifespan supplied to the writer (#3299)' do
  before do
    allow_any_instance_of(Onetime::Secret).to receive(:ciphertext=)
    allow(Onetime::Customer).to receive(:increment_secrets_active)
    allow(Onetime::DailyMetric).to receive(:increment)
  end

  ['3600', 3600.0, 3600].each do |seconds|
    it "hands integer durations to atomic_write for #{seconds.class} input" do
      expect(Familia).to receive(:atomic_write).once do |secret, receipt, &registrations|
        expect(secret.lifespan).to eql(3600)
        expect(receipt.lifespan).to eql(3600)
        expect(receipt.secret_ttl).to eql(3600)
        expect(secret.default_expiration).to eq(3600)
        expect(receipt.default_expiration).to eq(7200)
        registrations&.call
        true
      end

      described_class.spawn_pair('anon', seconds, 'synthetic duration fixture', expiration_notifications: false)
    end
  end
end
