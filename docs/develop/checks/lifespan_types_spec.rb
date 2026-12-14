# frozen_string_literal: true

require 'spec_helper'
require 'onetime/incoming/recipient_resolver'

RSpec.describe 'Integer lifespan at creation (#3299)' do
  describe Onetime::Receipt, type: :integration do
    before(:all) { Onetime.boot! :test }

    before do
      allow(Onetime::Customer).to receive(:increment_secrets_active)
      allow(Onetime::DailyMetric).to receive(:increment)
    end

    ['3600', 3600.0, 3600].each do |seconds|
      it "reloads integer seconds and float timestamps for #{seconds.class} input" do
        receipt, secret = Onetime::Receipt.spawn_pair(
          'anon', seconds, 'synthetic duration fixture', expiration_notifications: false
        )

        # Check getters before safe_dump can hide a string at rest.
        # Familia expiration helpers may return floating-point durations.
        expect(receipt.default_expiration).to eq(7200)
        expect(secret.default_expiration).to eq(3600)
        loaded_secret = Onetime::Secret.load(secret.objid)
        loaded_receipt = Onetime::Receipt.load(receipt.objid)
        expect(loaded_receipt.secret_ttl).to eql(3600)
        [loaded_secret, loaded_receipt].each do |record|
          expect(record.lifespan).to eql(3600)
          expect(record.created).to be_a(Float)
          expect(record.updated).to be_a(Float)
          data = record.safe_dump
          expect(data.fetch(:lifespan)).to eql(3600)
          expect(data.fetch(:secret_ttl)).to eql(3600)
          expect(data.fetch(:created)).to eql(record.created)
          expect(data.fetch(:updated)).to eql(record.updated)
        end
        expect(loaded_receipt.safe_dump.fetch(:receipt_ttl)).to eql(3600)
      ensure
        secret&.delete!
        receipt&.delete!
      end
    end
  end

  describe Onetime::Incoming::RecipientResolver do
    let(:defaults) { File.join(Onetime::HOME, 'etc', 'defaults', 'config.defaults.yaml') }

    [
      ['3600', 3600, 3600],
      ['"3600"', '3600', 3600],
      ['3600.0', 3600.0, 3600],
      ['10800', 10_800, 7200],
    ].each do |incoming, parsed, resolved|
      it "resolves canonical incoming TTL for #{incoming.inspect} through ERB, YAML and policy" do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with('INCOMING_DEFAULT_TTL').and_return(incoming)
        allow(ENV).to receive(:[]).with('DEFAULT_TTL').and_return('1800.0')
        allow(ENV).to receive(:[]).with('SECRET').and_return('synthetic configuration fixture')
        allow(Onetime).to receive(:d9s_enabled=)

        raw = Onetime::Config.load(defaults)
        expect(raw.dig('features', 'incoming', 'default_ttl')).to eql(parsed)
        expect(raw.dig('site', 'secret_options', 'default_ttl')).to eql(1800.0)
        config = Onetime::Config.after_load(raw)
        expect(config.get('site.secret_options.default_ttl')).to eql(1800)
        expect(config.get('features.incoming.default_ttl')).to eql(parsed.to_i)

        allow(Onetime).to receive(:conf).and_return(config)
        allow(Onetime).to receive(:incoming_public_recipients).and_return([])
        resolver = described_class.new(domain_strategy: :canonical)
        allow(resolver).to receive(:guest_ceiling).and_return(7200)
        expect(resolver.config_data.fetch(:default_ttl)).to eql(resolved)
      end
    end
  end
end
