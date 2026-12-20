# frozen_string_literal: true

# D012. Run with tests/lanes/run unit --only tasks/develop/checks/provider_records_spec.rb
require 'spec_helper'
require 'onetime/models/custom_domain/mailer_config'
require 'onetime/mail/sender_strategies/lettermint_sender_strategy'
require 'onetime/mail/sender_strategies/smtp2go_sender_strategy'

RSpec.describe 'Provider indicators on normalized DNS records' do
  def indicators(provider, display, checks, status: 'pending')
    config = Onetime::CustomDomain::MailerConfig.new(
      domain_id: 'sample',
      from_address: 'sample@example.com',
      provider: provider,
      from_name: 'Sample',
    )
    allow(config).to receive(:dns_records).and_return(double(value: display))
    allow(config).to receive(:dns_check_results).and_return(double(value: []))
    data = { 'status' => status, 'dns_records' => checks }
    allow(config).to receive(:provider_dns_data).and_return(double(value: data))
    config.required_dns_records.map { |record| record['provider_verified'] }
  end

  def lettermint_records(records)
    strategy = Onetime::Mail::SenderStrategies::LettermintSenderStrategy.new
    strategy.send(:normalize_dns_records, records)
  end

  it 'maps Lettermint fqdn, hostname and content before looking up status' do
    records = lettermint_records([
      { 'type' => 'cname', 'fqdn' => 'one.example.com', 'content' => 'one.example.net', 'status' => 'active' },
      { 'type' => 'cname', 'hostname' => 'two.example.com', 'content' => 'two.example.net', 'status' => 'pending' },
    ])
    expect(records.map { |r| r['name'] }).to eq(%w[one.example.com two.example.com])
    expect(indicators('lettermint', records, records.reverse)).to eq([true, false])
  end

  it 'maps SMTP2GO selectors to full names and independent indicators' do
    strategy = Onetime::Mail::SenderStrategies::Smtp2goSenderStrategy.new
    records = strategy.send(:build_dns_records, {
      'fulldomain' => 'example.com',
      'dkim_selector' => 'abc', 'dkim_value' => 'dkim.example.net', 'dkim_verified' => true,
      'rpath_selector' => 'mail', 'rpath_value' => 'bounce.example.net', 'rpath_verified' => false,
    })
    expect(records.map { |r| r['name'] }).to eq(%w[abc._domainkey.example.com mail.example.com])
    expect(indicators('smtp2go', records, records.reverse)).to eq([true, false])
  end

  it 'uses the overall status in the absence of provider rows' do
    display = [{ 'type' => 'CNAME', 'name' => 'mail.example.com', 'value' => 'mail.example.net' }]
    expect(indicators('lettermint', display, [], status: 'verified')).to eq([true])
  end

  it 'respects a single name-only provider result' do
    display = [{ 'type' => 'TXT', 'name' => 'mail.example.com', 'value' => 'first' }]
    checks = [{ 'name' => 'mail.example.com', 'status' => 'active' }]
    expect(indicators('lettermint', display, checks)).to eq([true])
  end

  # Synthetic variation. No observed provider response establishes this layout.
  %w[TXT MX].each do |second_type|
    it "keeps same-name TXT and #{second_type} statuses separate" do
      records = lettermint_records([
        { 'type' => 'TXT', 'name' => 'mail.example.com', 'value' => 'first', 'status' => 'active' },
        { 'type' => second_type, 'name' => 'mail.example.com', 'value' => 'second', 'status' => 'pending' },
      ])
      aggregate_failures do
        expect(indicators('lettermint', records, records)).to eq([true, false])
        expect(indicators('lettermint', records, records.reverse)).to eq([true, false])
      end
    end
  end
end
