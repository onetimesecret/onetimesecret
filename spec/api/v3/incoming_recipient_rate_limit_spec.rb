# spec/api/v3/incoming_recipient_rate_limit_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../apps/api/incoming/application'

# The other Incoming specs replace the rate limiter. This one runs it, to test
# which submissions it counts and which keys it writes.
RSpec.describe 'Incoming Secrets rate limit subjects', type: :integration do
  before(:all) { Onetime.boot! :test }

  let(:run_id) { SecureRandom.hex(6) }
  let(:ip) { "client-#{run_id}" }
  let(:recipient_hash) { Digest::SHA256.hexdigest(run_id) }
  let(:max_per_recipient) { 5 }
  let(:domain_config) { { default_ttl: 3600, memo_max_length: 50 } }
  let(:redis) { Familia.dbclient }

  before do
    @keys_before = all_limiter_keys
    conf = YAML.load(YAML.dump(OT.conf))
    ((conf['features'] ||= {})['incoming'] ||= {})['rate_limit'] = {
      'enabled' => true, 'max_per_ip' => 3, 'max_per_recipient' => max_per_recipient,
      'window' => 60, 'lockout' => 60
    }
    allow(OT).to receive(:conf).and_return(OT::Config.wrap(conf))
  end

  after do
    keys = limiter_keys
    redis.del(*keys) unless keys.empty?
  end

  def all_limiter_keys
    redis.scan_each(match: 'incoming:*').to_a.uniq
  end

  # The keys this example wrote.
  def limiter_keys
    all_limiter_keys - @keys_before
  end

  def submission(recipient, client_ip: ip)
    strategy = double('IncomingStrategy', user: nil, session: {}, auth_method: 'noauth',
      metadata: { domain_strategy: 'canonical', display_domain: nil, ip: client_ip })
    logic    = Incoming::Logic::CreateIncomingSecret.new(strategy,
      { 'secret' => { 'secret' => 'rate limit fixture', 'recipient' => recipient } })
    resolver = instance_double(Onetime::Incoming::RecipientResolver,
      require_domain_entitlement!: true, enabled?: true, config_data: domain_config)
    allow(resolver).to receive(:lookup) { |hash| hash == recipient_hash ? 'configured@example.com' : nil }
    allow(logic).to receive(:resolver).and_return(resolver)
    logic
  end

  it 'writes no key for a recipient that is not configured, whatever its length' do
    ['unknown', 'a' * 64, 'b' * 100_000].each do |value|
      expect { submission(value).raise_concerns }.to raise_error(Onetime::FormError, 'Invalid recipient')
    end

    expect(limiter_keys).to eq(["incoming:locked:ip:#{ip}"])
  end

  it 'still counts such a submission against the client IP' do
    3.times { expect { submission('unknown').raise_concerns }.to raise_error(Onetime::FormError) }

    expect { submission(recipient_hash).raise_concerns }.to raise_error(Onetime::LimitExceeded) do |error|
      expect(error.max_attempts).to eq(3)
    end
  end

  it 'writes only the start of an unknown recipient to the log' do
    logic = submission('c' * 5000)
    allow(logic).to receive(:secret_logger).and_return(logger = spy('SecretLogger'))

    expect { logic.raise_concerns }.to raise_error(Onetime::FormError)

    expect(logger).to have_received(:warn).with(anything, recipient_hash: 'c' * 64)
  end

  it 'counts a submission once for its client IP and once for a configured recipient' do
    submission(recipient_hash).raise_concerns

    expect(redis.get("incoming:attempts:ip:#{ip}")).to eq('1')
    expect(redis.get("incoming:attempts:rcpt:#{recipient_hash}")).to eq('1')
  end

  it 'caps a configured recipient across client IPs' do
    max_per_recipient.times { |n| submission(recipient_hash, client_ip: "#{ip}-#{n}").raise_concerns }

    expect { submission(recipient_hash, client_ip: "#{ip}-last").raise_concerns }
      .to raise_error(Onetime::LimitExceeded) { |error| expect(error.max_attempts).to eq(max_per_recipient) }
  end

  context 'when the submission is refused for another field' do
    let(:domain_config) { { default_ttl: 3600, memo_max_length: 50, passphrase_input_required: true } }

    it 'still counts against the configured recipient' do
      expect { submission(recipient_hash).raise_concerns }.to raise_error(Onetime::FormError, /passphrase/i)

      expect(redis.get("incoming:attempts:rcpt:#{recipient_hash}")).to eq('1')
    end
  end
end
