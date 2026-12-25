# spec/unit/onetime/domain_validation/record_resolver_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/domain_validation/record_resolver'

# Runs against DNS servers on loopback sockets. RecordResolver changes how
# Resolv reacts to a reply, through parts of Resolv that have no documented
# interface: a change in them on a gem upgrade has to fail here.
RSpec.describe Onetime::DomainValidation::RecordResolver do
  txt   = Resolv::DNS::Resource::IN::TXT
  rcode = Resolv::DNS::RCode

  include_context 'with a loopback DNS server'

  let(:hostname) { 'mail.example.com' }
  let(:search) { [] }

  def lookup(*servers)
    allow(Resolv::DNS::Config).to receive(:default_config_hash).and_return(
      nameserver_port: servers.map { |server| ['127.0.0.1', server.port] }, search: search, ndots: 1,
    )
    resolver = described_class.build(timeout: 0.2)
    resolver.getresources(hostname, Resolv::DNS::Resource::IN::TXT).map { |resource| resource.strings.join }
  ensure
    resolver&.close
  end

  it 'returns the records of the name' do
    server = start_server { |s, q, _| s.reply_to(q, answers: [[nil, txt.new('a')], [nil, txt.new('b')]]) }

    expect(lookup(server)).to eq(%w[a b])
    expect(server.queries).to eq([[hostname, :udp]])
  end

  it 'returns nothing for NXDOMAIN and for an answer without records' do
    [rcode::NXDomain, rcode::NoError].each do |code|
      server = start_server { |s, q, _| s.reply_to(q, rcode: code) }

      expect(lookup(server)).to eq([])
    end
  end

  { 'SERVFAIL' => rcode::ServFail, 'REFUSED' => rcode::Refused }.each do |name, code|
    # Resolv ends the lookup here too, with an empty list.
    it "raises on #{name}, and does not ask the next nameserver" do
      failing = start_server { |s, q, _| s.reply_to(q, rcode: code) }
      healthy = start_server { |s, q, _| s.reply_to(q, answers: [[nil, txt.new('v')]]) }

      expect { lookup(failing, healthy) }
        .to raise_error(Resolv::DNS::Config::OtherResolvError, "DNS server failure: #{hostname}")
      expect([failing, healthy].map { |server| server.queries.size }).to eq([1, 0])
    end
  end

  it 'raises when no nameserver answers, and not as a server failure' do
    silent = start_server { |_s, _q, _| nil }

    expect { lookup(silent) }.to raise_error(an_instance_of(Resolv::ResolvError))
  end

  it 'takes the answer of the next nameserver after a timeout' do
    silent  = start_server { |_s, _q, _| nil }
    healthy = start_server { |s, q, _| s.reply_to(q, answers: [[nil, txt.new('v')]]) }

    expect(lookup(silent, healthy)).to eq(['v'])
  end

  it 'asks again over TCP when the answer is truncated' do
    server = start_server do |s, q, transport|
      transport == :udp ? s.reply_to(q, tc: 1) : s.reply_to(q, answers: [[nil, txt.new('long')]])
    end

    expect(lookup(server)).to eq(['long'])
  end

  # Resolv asks for "mail.example.com.internal.test" after NXDOMAIN for
  # "mail.example.com". The name itself has been answered by then.
  context 'when the system has a search list' do
    let(:search) { ['internal.test'] }

    def answering(name_code, &suffixed)
      start_server do |s, q, transport|
        next s.reply_to(q, rcode: name_code) if q.question.first[0].to_s == hostname

        suffixed.call(s, q, transport)
      end
    end

    it 'returns nothing for NXDOMAIN when the lookup of the longer name fails' do
      failing = answering(rcode::NXDomain) { |s, q, _| s.reply_to(q, rcode: rcode::ServFail) }
      silent  = answering(rcode::NXDomain) { |_s, _q, _| nil }

      expect(lookup(failing)).to eq([])
      expect(lookup(silent)).to eq([])
    end

    it 'raises on a server failure for the name itself' do
      server = answering(rcode::ServFail) { |s, q, _| s.reply_to(q, rcode: rcode::NXDomain) }

      expect { lookup(server) }.to raise_error(Resolv::DNS::Config::OtherResolvError)
    end
  end
end
