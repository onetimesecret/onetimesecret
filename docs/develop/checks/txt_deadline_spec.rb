# frozen_string_literal: true

require 'spec_helper'
require 'onetime/domain_validation/txt_resolver'

# D046. Offset one resolver's monotonic clock after the real loopback UDP
# response. This is a sensitivity check, not a reconstruction of CI timing.
RSpec.describe Onetime::DomainValidation::TxtResolver do
  include_context 'with a loopback DNS server'

  [0.2, 1].each do |budget|
    it "uses the remaining exchange budget after UDP (#{budget}s)" do
      server = start_server do |s, q, transport|
        if transport == :udp
          s.reply_to(q, tc: 1)
        else
          s.reply_to(q, answers: [[nil, Resolv::DNS::Resource::IN::TXT.new('over-tcp')]])
        end
      end
      resolver = described_class.new(
        nameservers: [['127.0.0.1', server.port]],
        timeout: 2,
        attempt_timeout: budget,
      )
      offset   = 0.0
      allow(resolver).to(receive(:monotonic).and_wrap_original { |clock| clock.call + offset })
      allow(resolver).to receive(:udp_exchange).and_wrap_original do |exchange, *args|
        exchange.call(*args).tap { offset += 0.3 }
      end
      lookup   = -> { resolver.lookup('synthetic.example.com') }

      if budget < 0.3
        expect { lookup.call }.to raise_error(described_class::NoReplyError, /timed out before TCP retry/)
        expect(server.queries.map(&:last).uniq).to eq([:udp])
      else
        expect(lookup.call.values).to eq(['over-tcp'])
        expect(server.queries.map(&:last)).to eq([:udp, :tcp])
      end
    end
  end
end
