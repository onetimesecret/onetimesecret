# apps/internal/acme/spec/application_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'rack/test'
require 'rack/mock_request'
require_relative '../../../../apps/internal/acme/application'

RSpec.describe Internal::ACME::Application, type: :request, acme_integration: true do

  # Bypass the universal middleware stack (locale, session, CSRF, etc.)
  # which requires a fully booted app with locale data. The ACME spec
  # only tests domain validation, LocalhostOnly, and routing — none of
  # which depend on the universal stack. LocalhostOnly is added via the
  # class-level `use` call, so it is still applied.
  before do
    allow(Onetime::Application::MiddlewareStack).to receive(:configure)
  end

  let(:app) { described_class.new }

  # The refusal log keeps a per-process window; start each example clean.
  before { Internal::ACME::RefusalLog.reset! }

  describe '.should_skip_loading?' do
    def conf_with_domains(section)
      allow(OT).to receive(:conf).and_return(Onetime::Config.wrap('features' => { 'domains' => section }))
    end

    it 'loads the app when the ACME endpoint is enabled' do
      conf_with_domains('acme' => { 'enabled' => true })
      expect(described_class.should_skip_loading?).to be(false)
    end

    it 'skips the app when the ACME endpoint is disabled or unset' do
      [{ 'acme' => { 'enabled' => false } }, { 'acme' => { 'enabled' => nil } }, {}].each do |section|
        conf_with_domains(section)
        expect(described_class.should_skip_loading?).to be(true), section.inspect
      end
    end

    it 'skips the app before boot' do
      allow(OT).to receive(:conf).and_return(nil)
      expect(described_class.should_skip_loading?).to be(true)
    end
  end

  describe 'middleware registration' do
    it 'registers LocalhostOnly in the middleware stack' do
      middleware_classes = described_class.middleware.map(&:first)
      expect(middleware_classes).to include(Internal::ACME::LocalhostOnly)
    end
  end

  describe 'GET /ask' do
    let(:verified_domain) do
      double('CustomDomain',
             display_domain: 'verified.example.com',
             ready?: true, serving_authorized?: true)
    end

    let(:unverified_domain) do
      double('CustomDomain',
             display_domain: 'unverified.example.com',
             ready?: false, serving_authorized?: true, verification_state: :pending)
    end

    # Rack::Test defaults REMOTE_ADDR to 127.0.0.1, so LocalhostOnly
    # allows requests through without additional setup.

    context 'with verified domain' do
      before do
        allow(Onetime::CustomDomain).to receive(:record_for_display_domain)
          .with('verified.example.com')
          .and_return(verified_domain)
      end

      it 'returns 200 OK' do
        get '/ask', domain: 'verified.example.com'
        expect(last_response.status).to eq(200)
      end

      it 'returns OK text' do
        get '/ask', domain: 'verified.example.com'
        expect(last_response.body).to eq('OK')
      end

      it 'sets content-type to text/plain' do
        get '/ask', domain: 'verified.example.com'
        expect(last_response.headers['content-type']).to eq('text/plain')
      end

      it 'logs the check result' do
        expect(OT).to receive(:info).with(/Domain check: verified\.example\.com -> 200/)
        get '/ask', domain: 'verified.example.com'
      end

      context 'with check_verification param (ignored at HTTP layer)' do
        it 'still returns 200 OK for verified domain' do
          get '/ask', domain: 'verified.example.com', check_verification: 'false'
          expect(last_response.status).to eq(200)
        end
      end
    end

    context 'with unverified domain' do
      before do
        allow(Onetime::CustomDomain).to receive(:record_for_display_domain)
          .with('unverified.example.com')
          .and_return(unverified_domain)
      end

      it 'returns 403 Forbidden' do
        get '/ask', domain: 'unverified.example.com'
        expect(last_response.status).to eq(403)
      end

      it 'returns Forbidden text' do
        get '/ask', domain: 'unverified.example.com'
        expect(last_response.body).to eq('Forbidden')
      end

      it 'logs the check result' do
        expect(OT).to receive(:info).with(/Domain check: unverified\.example\.com -> 403/)
        get '/ask', domain: 'unverified.example.com'
      end

      # The check_verification query parameter is no longer honored at
      # the HTTP layer to prevent local processes from bypassing DNS
      # verification. Verification is always enforced.
      context 'ignores check_verification query parameter' do
        it 'enforces verification even when check_verification=false' do
          get '/ask', domain: 'unverified.example.com', check_verification: 'false'
          expect(last_response.status).to eq(403)
        end

        it 'enforces verification when check_verification=true' do
          get '/ask', domain: 'unverified.example.com', check_verification: 'true'
          expect(last_response.status).to eq(403)
        end
      end
    end

    # ready? alone does not answer for a record with no organization, which
    # is never served (CustomDomain#serving_authorized?).
    context 'with a ready domain that has no organization' do
      let(:orphan) do
        Onetime::CustomDomain.new(display_domain: 'orphan.example.com').tap do |record|
          record.txt_validation_value = 'challenge-value'
          record.ownership_verified   = true
          record.resolving            = true
        end
      end

      before do
        allow(Onetime::CustomDomain).to receive(:record_for_display_domain)
          .with('orphan.example.com')
          .and_return(orphan)
      end

      it 'returns 403 Forbidden' do
        expect([orphan.ready?, orphan.serving_authorized?]).to eq([true, false])

        get '/ask', domain: 'orphan.example.com'
        expect(last_response.status).to eq(403)
      end
    end

    context 'with non-existent domain' do
      before do
        allow(Onetime::CustomDomain).to receive(:record_for_display_domain)
          .with('nonexistent.example.com')
          .and_return(nil)
      end

      it 'returns 403 Forbidden' do
        get '/ask', domain: 'nonexistent.example.com'
        expect(last_response.status).to eq(403)
      end

      it 'returns Forbidden text' do
        get '/ask', domain: 'nonexistent.example.com'
        expect(last_response.body).to eq('Forbidden')
      end

      it 'still returns 403 with check_verification=false (domain must exist)' do
        get '/ask', domain: 'nonexistent.example.com', check_verification: 'false'
        expect(last_response.status).to eq(403)
      end
    end

    context 'without domain parameter' do
      it 'returns 400 Bad Request' do
        get '/ask'
        expect(last_response.status).to eq(400)
      end

      it 'returns descriptive error message' do
        get '/ask'
        expect(last_response.body).to include('domain parameter required')
      end

      it 'logs missing parameter' do
        expect(OT).to receive(:ld).with(/Missing domain parameter/)
        get '/ask'
      end
    end

    context 'with empty domain parameter' do
      it 'returns 400 Bad Request' do
        get '/ask', domain: ''
        expect(last_response.status).to eq(400)
      end
    end

    # Caddy sends the SNI name in A-label form, while CustomDomain may have
    # indexed the name in Unicode, as typed. The lookup tries both forms
    # (CustomDomain.display_domain_id_for); only the index is stubbed here.
    context 'with an internationalised domain' do
      let(:idn_domain) do
        double('CustomDomain', display_domain: 'bücher.example', ready?: true, serving_authorized?: true)
      end
      let(:index) { double('display_domain_index') }

      before do
        allow(index).to receive(:get).and_return(nil)
        allow(index).to receive(:get).with('bücher.example').and_return('domain-id-1')
        allow(Onetime::CustomDomain).to receive(:display_domain_index).and_return(index)
        allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('domain-id-1').and_return(idn_domain)
      end

      it 'allows a name indexed in Unicode when asked by its A-label' do
        get '/ask', domain: 'xn--bcher-kva.example'
        expect(last_response.status).to eq(200)
      end

      it 'allows it when asked by its U-label' do
        get '/ask', domain: 'bücher.example'
        expect(last_response.status).to eq(200)
      end

      it 'matches the A-label case-insensitively' do
        get '/ask', domain: 'XN--BCHER-KVA.example'
        expect(last_response.status).to eq(200)
      end

      it 'answers 403 for a different A-label' do
        get '/ask', domain: 'xn--bcher-kvb.example'
        expect(last_response.status).to eq(403)
      end

      # Punycode of the decomposed spelling (u + combining diaeresis) decodes
      # and NFC-folds to the same Unicode string, but it is a different DNS
      # name, so the stored name's verification must not cover it.
      it 'answers 403 for an A-label that only decodes to the stored name' do
        get '/ask', domain: 'xn--bucher-xyd.example'
        expect(last_response.status).to eq(403)
      end

      it 'answers 403 for an A-label whose punycode decodes to an indexed ASCII name' do
        allow(index).to receive(:get).with('plain.example').and_return('domain-id-1')
        get '/ask', domain: 'xn--plain-.example'
        expect(last_response.status).to eq(403)
      end

      it 'answers 403 for an A-label encoding an upper-case letter' do
        get '/ask', domain: 'xn--bcher-2pa.example'
        expect(last_response.status).to eq(403)
      end

      it 'answers 403 for the punycode of the A-label itself' do
        get '/ask', domain: 'xn--xn--bcher-kva-.example'
        expect(last_response.status).to eq(403)
      end

      it 'answers 403, not 500, for an overlong label' do
        get '/ask', domain: "#{'ü' * 70}.example"
        expect(last_response.status).to eq(403)
      end

      it 'answers 403, not 500, for malformed punycode' do
        get '/ask', domain: 'xn--@@.example'
        expect(last_response.status).to eq(403)
      end

      it 'answers 403, not 500, for an overlong name' do
        get '/ask', domain: "xn--bcher-kva.#{(['a' * 60] * 5).join('.')}.example"
        expect(last_response.status).to eq(403)
      end
    end

    context 'with a domain indexed in A-label form' do
      let(:idn_domain) do
        double('CustomDomain', display_domain: 'xn--bcher-kva.example', ready?: true, serving_authorized?: true)
      end
      let(:index) { double('display_domain_index') }

      before do
        allow(index).to receive(:get).and_return(nil)
        allow(index).to receive(:get).with('xn--bcher-kva.example').and_return('domain-id-2')
        allow(Onetime::CustomDomain).to receive(:display_domain_index).and_return(index)
        allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('domain-id-2').and_return(idn_domain)
      end

      it 'allows it when asked by its A-label' do
        get '/ask', domain: 'xn--bcher-kva.example'
        expect(last_response.status).to eq(200)
      end

      it 'allows it when asked by its U-label' do
        get '/ask', domain: 'bücher.example'
        expect(last_response.status).to eq(200)
      end

      it 'answers 403 for the punycode of that A-label' do
        get '/ask', domain: 'xn--xn--bcher-kva-.example'
        expect(last_response.status).to eq(403)
      end

      it 'answers 403 for the decomposed spelling' do
        get '/ask', domain: 'xn--bucher-xyd.example'
        expect(last_response.status).to eq(403)
      end
    end

    # Issue #4969: a 403 in the request log could not be traced to a name.
    context 'refusal log' do
      before do
        allow(Onetime::CustomDomain).to receive(:record_for_display_domain).and_return(nil)
        allow(Onetime::CustomDomain).to receive(:record_for_display_domain)
          .with('unverified.example.com').and_return(unverified_domain)
        allow(OT).to receive(:lw)
        allow(OT).to receive(:ld)
      end

      it 'logs the name and the reason at warn' do
        get '/ask', domain: 'nonexistent.example.com'
        get '/ask', domain: 'unverified.example.com'

        expect(OT).to have_received(:lw).with(/Refused certificate permission for nonexistent\.example\.com: unknown/)
        expect(OT).to have_received(:lw).with(/Refused certificate permission for unverified\.example\.com: not_resolving/)
      end

      it 'logs nothing at warn for an allowed name' do
        allow(Onetime::CustomDomain).to receive(:record_for_display_domain)
          .with('verified.example.com').and_return(verified_domain)

        get '/ask', domain: 'verified.example.com'

        expect(OT).not_to have_received(:lw)
      end

      it 'writes at most LIMIT lines a window, then reports the rest in one line' do
        limit = Internal::ACME::RefusalLog::LIMIT
        allow(Familia).to receive(:now).and_return(Time.at(1_800_000_000))
        (limit + 3).times { |i| get '/ask', domain: "scan-#{i}.example.com" }

        expect(OT).to have_received(:lw).exactly(limit).times
        expect(OT).to have_received(:ld).with(/Refused certificate permission/).exactly(3).times

        allow(Familia).to receive(:now).and_return(Time.at(1_800_000_000 + Internal::ACME::RefusalLog::WINDOW))
        get '/ask', domain: 'later.example.com'

        expect(OT).to have_received(:lw).with(/3 further certificate permission refusal\(s\) not logged/)
        expect(OT).to have_received(:lw).with(/for later\.example\.com: unknown/)
      end

      it 'logs a repeated name once a window, leaving the lines to other names' do
        limit = Internal::ACME::RefusalLog::LIMIT
        allow(Familia).to receive(:now).and_return(Time.at(1_800_000_000))
        (limit + 5).times { get '/ask', domain: 'busy.example.com' }
        get '/ask', domain: 'Busy.Example.com'
        get '/ask', domain: 'other.example.com'

        expect(OT).to have_received(:lw).with(/for busy\.example\.com: unknown/).once
        expect(OT).to have_received(:lw).with(/for other\.example\.com: unknown/).once
        expect(OT).to have_received(:lw).twice
        expect(OT).to have_received(:ld).with(/Refused certificate permission/).exactly(limit + 5).times

        allow(Familia).to receive(:now).and_return(Time.at(1_800_000_000 + Internal::ACME::RefusalLog::WINDOW))
        get '/ask', domain: 'busy.example.com'

        expect(OT).to have_received(:lw).with(/#{limit + 5} further certificate permission refusal\(s\) not logged/)
        expect(OT).to have_received(:lw).with(/for busy\.example\.com: unknown/).twice
      end

      it 'logs a name again when its reason changes' do
        get '/ask', domain: 'unverified.example.com'
        allow(unverified_domain).to receive(:verification_state).and_return(:unverified)
        get '/ask', domain: 'unverified.example.com'

        expect(OT).to have_received(:lw).with(/for unverified\.example\.com: not_resolving/).once
        expect(OT).to have_received(:lw).with(/for unverified\.example\.com: no_challenge/).once
      end

      it 'keeps lines for refused custom domains when unknown names fill theirs' do
        limit = Internal::ACME::RefusalLog::LIMIT
        allow(Familia).to receive(:now).and_return(Time.at(1_800_000_000))
        (limit + 3).times { |i| get '/ask', domain: "scan-#{i}.example.com" }
        get '/ask', domain: 'unverified.example.com'

        expect(OT).to have_received(:lw).with(/: unknown/).exactly(limit).times
        expect(OT).to have_received(:lw).with(/for unverified\.example\.com: not_resolving/).once
      end

      it 'limits the lines for refused custom domains separately' do
        limit = Internal::ACME::RefusalLog::LIMIT
        allow(Onetime::CustomDomain).to receive(:record_for_display_domain).and_return(unverified_domain)
        allow(Familia).to receive(:now).and_return(Time.at(1_800_000_000))
        (limit + 2).times { |i| get '/ask', domain: "pending-#{i}.example.com" }

        expect(OT).to have_received(:lw).with(/: not_resolving/).exactly(limit).times
        expect(OT).to have_received(:ld).with(/Refused certificate permission/).twice
      end

      it 'logs the name on one bounded, printable line' do
        get '/ask', domain: "evil.example.com\nforged line #{'a' * 300}"

        expect(OT).to have_received(:lw) do |line|
          expect(line).not_to include("\n")
          expect(line).to include('evil.example.com?forged?line')
          expect(line).to include('…')
        end
      end
    end

    describe '.refusal_reason' do
      def record(**attrs)
        double('CustomDomain', { org_id: 'org1', serving_authorized?: true, ready?: false }.merge(attrs))
      end

      {
        'no organization' => [{ org_id: '', serving_authorized?: false }, 'no_organization'],
        'ownership not proven' => [{ serving_authorized?: false }, 'unverified'],
        'no TXT challenge' => [{ verification_state: :unverified }, 'no_challenge'],
        'not resolving' => [{ verification_state: :pending }, 'not_resolving'],
        'resolving but not verified' => [{ verification_state: :resolving }, 'unverified'],
        'ready' => [{ ready?: true }, nil],
      }.each do |label, (attrs, reason)|
        it "is #{reason.inspect} for #{label}" do
          allow(Onetime::CustomDomain).to receive(:record_for_display_domain).and_return(record(**attrs))
          expect(described_class.refusal_reason('x.example.com')).to eq(reason)
        end
      end

      # The real record_for_display_domain runs, so this also checks that
      # the lookup lets a datastore error through instead of reading it as
      # no record (which would report 'unknown').
      it 'distinguishes a failed datastore lookup from an unknown name' do
        allow(Onetime::CustomDomain).to receive(:display_domain_id_for).and_raise(Redis::CannotConnectError)

        expect(described_class.refusal_reason('x.example.com')).to eq('error (Redis::CannotConnectError)')
      end

      it 'is unknown for a name with no custom domain' do
        allow(Onetime::CustomDomain).to receive(:record_for_display_domain).and_return(nil)
        expect(described_class.refusal_reason('x.example.com')).to eq('unknown')
      end
    end

    context 'when database error occurs' do
      before do
        allow(Onetime::CustomDomain).to receive(:record_for_display_domain)
          .and_raise(StandardError, 'Database connection failed')
      end

      it 'logs the error at debug, not once per request at error level' do
        allow(OT).to receive(:ld)
        expect(OT).to receive(:ld).with(/Error checking domain error\.example\.com: StandardError: Database connection failed/)
        expect(OT).not_to receive(:le)
        get '/ask', domain: 'error.example.com'
      end

      it 'writes the error class in the rate-limited refusal line' do
        allow(OT).to receive(:lw)
        expect(OT).to receive(:lw).with(/Refused certificate permission for error\.example\.com: error \(StandardError\)/)
        get '/ask', domain: 'error.example.com'
      end

      it 'returns 403 Forbidden (fail closed)' do
        get '/ask', domain: 'error.example.com'
        expect(last_response.status).to eq(403)
      end
    end
  end

  describe 'LocalhostOnly middleware' do
    let(:verified_domain) do
      double('CustomDomain', display_domain: 'example.com', ready?: true, serving_authorized?: true)
    end

    before do
      allow(Onetime::CustomDomain).to receive(:record_for_display_domain)
        .and_return(verified_domain)
    end

    # NOTE: REMOTE_ADDR is a CGI variable, not an HTTP header. Rack::Test's
    # `header` method prefixes with HTTP_, so we pass REMOTE_ADDR via the
    # env hash (third argument to get/post) to set it correctly.

    context 'with IPv4 localhost' do
      it 'allows request from 127.0.0.1' do
        get '/ask', { domain: 'example.com' }, 'REMOTE_ADDR' => '127.0.0.1'
        expect(last_response.status).to eq(200)
      end
    end

    context 'with IPv6 localhost' do
      it 'allows request from ::1' do
        get '/ask', { domain: 'example.com' }, 'REMOTE_ADDR' => '::1'
        expect(last_response.status).to eq(200)
      end
    end

    context 'with IPv4-mapped IPv6 localhost' do
      it 'allows request from ::ffff:127.0.0.1' do
        get '/ask', { domain: 'example.com' }, 'REMOTE_ADDR' => '::ffff:127.0.0.1'
        expect(last_response.status).to eq(200)
      end
    end

    context 'with external IPv4 address' do
      it 'returns 401 Unauthorized from 192.168.1.1' do
        get '/ask', { domain: 'example.com' }, 'REMOTE_ADDR' => '192.168.1.1'
        expect(last_response.status).to eq(401)
      end

      it 'returns descriptive error message' do
        get '/ask', { domain: 'example.com' }, 'REMOTE_ADDR' => '192.168.1.1'
        expect(last_response.body).to include('localhost only')
      end

      it 'logs unauthorized access attempt' do
        expect(OT).to receive(:le).with(/Unauthorized access attempt from 192\.168\.1\.1/)
        get '/ask', { domain: 'example.com' }, 'REMOTE_ADDR' => '192.168.1.1'
      end
    end

    context 'with external IPv6 address' do
      it 'returns 401 Unauthorized' do
        get '/ask', { domain: 'example.com' }, 'REMOTE_ADDR' => '2001:0db8::1'
        expect(last_response.status).to eq(401)
      end
    end

    context 'with public IP address' do
      it 'returns 401 Unauthorized from 8.8.8.8' do
        get '/ask', { domain: 'example.com' }, 'REMOTE_ADDR' => '8.8.8.8'
        expect(last_response.status).to eq(401)
      end
    end

    context 'with private network address' do
      it 'returns 401 Unauthorized from 10.0.0.1' do
        get '/ask', { domain: 'example.com' }, 'REMOTE_ADDR' => '10.0.0.1'
        expect(last_response.status).to eq(401)
      end
    end

    context 'with nil REMOTE_ADDR' do
      it 'returns 401 Unauthorized' do
        get '/ask', { domain: 'example.com' }, 'REMOTE_ADDR' => nil
        expect(last_response.status).to eq(401)
      end
    end

    context 'with empty REMOTE_ADDR' do
      it 'returns 401 Unauthorized' do
        get '/ask', { domain: 'example.com' }, 'REMOTE_ADDR' => ''
        expect(last_response.status).to eq(401)
      end
    end

    # A reverse proxy on the same host reaches the app over loopback, so
    # every request it relays has a loopback peer. Caddy's own permission
    # request sends no forwarding header; a relayed one always carries one.
    context 'with a loopback peer that relayed the request' do
      {
        'X-Forwarded-For' => { 'HTTP_X_FORWARDED_FOR' => '203.0.113.9' },
        'X-Forwarded-For naming loopback' => { 'HTTP_X_FORWARDED_FOR' => '127.0.0.1' },
        'X-Real-IP' => { 'HTTP_X_REAL_IP' => '198.51.100.7' },
        'X-Client-IP' => { 'HTTP_X_CLIENT_IP' => '198.51.100.7' },
        'Forwarded' => { 'HTTP_FORWARDED' => 'for=203.0.113.9' },
        'X-Forwarded-Host only' => { 'HTTP_X_FORWARDED_HOST' => 'example.com' },
        'X-Forwarded-Proto only' => { 'HTTP_X_FORWARDED_PROTO' => 'https' },
        'Via' => { 'HTTP_VIA' => '1.1 proxy' },
        'CF-Connecting-IP' => { 'HTTP_CF_CONNECTING_IP' => '203.0.113.9' },
        'True-Client-IP' => { 'HTTP_TRUE_CLIENT_IP' => '203.0.113.9' },
      }.each do |label, headers|
        it "returns 401 Unauthorized for #{label}" do
          get '/ask', { domain: 'example.com' }, { 'REMOTE_ADDR' => '127.0.0.1' }.merge(headers)
          expect(last_response.status).to eq(401)
        end
      end

      it 'returns 401 over IPv6 loopback too' do
        get '/ask', { domain: 'example.com' }, 'REMOTE_ADDR' => '::1', 'HTTP_X_FORWARDED_FOR' => '203.0.113.9'
        expect(last_response.status).to eq(401)
      end

      it 'does not call the domain lookup' do
        get '/ask', { domain: 'example.com' }, 'REMOTE_ADDR' => '127.0.0.1', 'HTTP_X_FORWARDED_FOR' => '203.0.113.9'
        expect(Onetime::CustomDomain).not_to have_received(:record_for_display_domain)
      end

      # Fallback path only (no privacy middleware in front). In the real
      # stack the privacy middleware rewrites any present address header,
      # so a blank one is refused there; see the real-stack examples below.
      it 'ignores a blank forwarding header on the fallback path' do
        get '/ask', { domain: 'example.com' }, 'REMOTE_ADDR' => '127.0.0.1', 'HTTP_X_FORWARDED_FOR' => ' '
        expect(last_response.status).to eq(200)
      end
    end

    # In the main process IPPrivacyMiddleware runs first. It records its
    # verdicts on the raw peer and the original headers, then may rewrite
    # REMOTE_ADDR to the resolved client and delete forwarding headers.
    # The records decide; the rewritten REMOTE_ADDR does not.
    context 'with the privacy middleware records' do
      it 'refuses a non-loopback peer whose resolved address is loopback' do
        get '/ask', { domain: 'example.com' },
            'REMOTE_ADDR' => '127.0.0.1', 'otto.peer_loopback' => false, 'otto.peer_relayed' => false
        expect(last_response.status).to eq(401)
      end

      it 'refuses a relayed request whose forwarding headers were scrubbed' do
        get '/ask', { domain: 'example.com' },
            'REMOTE_ADDR' => '127.0.0.1', 'otto.peer_loopback' => true, 'otto.peer_relayed' => true
        expect(last_response.status).to eq(401)
      end

      it 'refuses a forwarding header still present when the record says direct' do
        get '/ask', { domain: 'example.com' },
            'REMOTE_ADDR' => '127.0.0.1', 'HTTP_X_FORWARDED_FOR' => '203.0.113.9',
            'otto.peer_loopback' => true, 'otto.peer_relayed' => false
        expect(last_response.status).to eq(401)
      end

      it 'allows a direct loopback call whose REMOTE_ADDR was masked' do
        get '/ask', { domain: 'example.com' },
            'REMOTE_ADDR' => '192.0.2.0', 'otto.peer_loopback' => true, 'otto.peer_relayed' => false
        expect(last_response.status).to eq(200)
      end

      it 'falls back to REMOTE_ADDR when the record is not a boolean' do
        get '/ask', { domain: 'example.com' },
            'REMOTE_ADDR' => '8.8.8.8', 'otto.peer_loopback' => 'true'
        expect(last_response.status).to eq(401)
      end

      it 'falls back to the live headers when the relay record is not a boolean' do
        get '/ask', { domain: 'example.com' },
            'REMOTE_ADDR' => '127.0.0.1', 'HTTP_X_FORWARDED_FOR' => '203.0.113.9',
            'otto.peer_loopback' => true, 'otto.peer_relayed' => 'false'
        expect(last_response.status).to eq(401)
      end
    end

    # The examples above inject the records by hand. These run the real
    # IPPrivacyMiddleware with the production config in front of the gate,
    # so a middleware reorder, an otto key rename or a dropped privacy mount
    # fails here: the gate would fall back to the masked REMOTE_ADDR, which
    # refuses IPv6-loopback Caddy and admits relays whose headers were
    # scrubbed.
    context 'behind the real IP privacy middleware' do
      def through_stack(remote_addr, headers = {})
        gate = Internal::ACME::LocalhostOnly.new(->(_env) { [200, {}, ['OK']] })
        security_config = Onetime::Application::MiddlewareStack.ip_privacy_security_config
        stack = Otto::Security::Middleware::IPPrivacyMiddleware.new(gate, security_config)
        env = Rack::MockRequest.env_for('/ask?domain=example.com', { 'REMOTE_ADDR' => remote_addr }.merge(headers))
        stack.call(env).first
      end

      def network_conf(network)
        allow(OT).to receive(:conf).and_return(Onetime::Config.wrap('site' => { 'network' => network }))
      end

      before { allow(OT).to receive(:le) }

      context 'with no trusted proxy configured' do
        before { network_conf({}) }

        it 'admits a direct IPv4 loopback call' do
          expect(through_stack('127.0.0.1')).to eq(200)
        end

        it 'admits a direct IPv6 loopback call, whose REMOTE_ADDR is masked' do
          expect(through_stack('::1')).to eq(200)
        end

        it 'refuses a loopback peer that relayed X-Forwarded-For' do
          expect(through_stack('127.0.0.1', 'HTTP_X_FORWARDED_FOR' => '203.0.113.9')).to eq(401)
        end

        it 'refuses a loopback peer that relayed only Forwarded' do
          expect(through_stack('127.0.0.1', 'HTTP_FORWARDED' => 'for=203.0.113.9')).to eq(401)
        end

        it 'refuses a loopback peer that relayed a blank X-Forwarded-For' do
          expect(through_stack('127.0.0.1', 'HTTP_X_FORWARDED_FOR' => ' ')).to eq(401)
        end

        it 'refuses a private peer claiming loopback in X-Forwarded-For' do
          expect(through_stack('10.0.0.5', 'HTTP_X_FORWARDED_FOR' => '127.0.0.1')).to eq(401)
        end
      end

      # Filter mode trusts the private ranges, loopback included, so a
      # co-located proxy's forwarded address is resolved into REMOTE_ADDR.
      context 'with filter-mode proxy trust' do
        before do
          network_conf('trusted_proxy' => { 'enabled' => true, 'mode' => 'filter' })
        end

        it 'admits a direct loopback call' do
          expect(through_stack('127.0.0.1')).to eq(200)
          expect(through_stack('::1')).to eq(200)
        end

        it 'refuses a loopback proxy relaying a public client' do
          expect(through_stack('127.0.0.1', 'HTTP_X_FORWARDED_FOR' => '203.0.113.9')).to eq(401)
        end

        it 'refuses a loopback proxy relaying a private client' do
          expect(through_stack('127.0.0.1', 'HTTP_X_FORWARDED_FOR' => '10.1.2.3')).to eq(401)
        end

        it 'refuses a private proxy forwarding a loopback client address' do
          expect(through_stack('10.0.0.5', 'HTTP_X_FORWARDED_FOR' => '127.0.0.1')).to eq(401)
        end
      end

      # A trust list that leaves loopback out makes the loopback peer
      # untrusted, and the middleware scrubs Forwarded and X-Forwarded-Host
      # before the gate runs. The pre-scrub record still refuses. Built from
      # an Otto config directly: the OTS filter mode always trusts loopback.
      context 'when the untrusted-peer scrub deletes the relay headers' do
        def through_scrubbing_stack(headers)
          gate = Internal::ACME::LocalhostOnly.new(->(_env) { [200, {}, ['OK']] })
          config = Otto::Security::Config.new
          config.ip_privacy_config.mask_private_ips = true
          config.add_trusted_proxy('10.0.0.0/8')
          stack = Otto::Security::Middleware::IPPrivacyMiddleware.new(gate, config)
          stack.call(Rack::MockRequest.env_for('/ask?domain=example.com', { 'REMOTE_ADDR' => '127.0.0.1' }.merge(headers))).first
        end

        it 'refuses a relay that sent only Forwarded or X-Forwarded-Host' do
          expect(through_scrubbing_stack('HTTP_FORWARDED' => 'for=203.0.113.9')).to eq(401)
          expect(through_scrubbing_stack('HTTP_X_FORWARDED_HOST' => 'example.com')).to eq(401)
        end

        it 'admits a direct loopback call' do
          expect(through_scrubbing_stack({})).to eq(200)
        end
      end
    end
  end

  describe 'POST /events' do
    let(:custom_domain) do
      instance_double(Onetime::CustomDomain, display_domain: 'shop.example.com')
    end
    let(:now) { 1_800_000_000 }

    before do
      allow(Familia).to receive(:now).and_return(Time.at(now))
      allow(Onetime::CustomDomain).to receive(:record_for_display_domain).and_return(nil)
      allow(Onetime::CustomDomain).to receive(:record_for_display_domain)
        .with('shop.example.com').and_return(custom_domain)
    end

    context 'with cert_failed' do
      it 'records the failure with the error, issuers and Caddy\'s event time to the millisecond and returns 204' do
        expect(custom_domain).to receive(:record_certificate_failure!).with(
          error: 'urn:ietf:params:acme:error:caa: CAA record forbids issuance', renewal: false,
          issuers: '[acme-v02.api.letsencrypt.org-directory acme.zerossl.com-v2-DV90]', at_ms: ((now - 5) * 1000) + 123,
        )

        post '/events', event: 'cert_failed', domain: 'shop.example.com',
                        error: 'urn:ietf:params:acme:error:caa: CAA record forbids issuance', renewal: 'false',
                        issuers: '[acme-v02.api.letsencrypt.org-directory acme.zerossl.com-v2-DV90]',
                        at: ((now - 5) * 1000 + 123).to_s

        expect(last_response.status).to eq(204)
        expect(last_response.body).to be_empty
      end

      it 'passes renewal through' do
        expect(custom_domain).to receive(:record_certificate_failure!).with(hash_including(renewal: true))

        post '/events', event: 'cert_failed', domain: 'shop.example.com', error: 'timeout', renewal: 'true'

        expect(last_response.status).to eq(204)
      end

      it 'stores the error as one bounded line' do
        expect(custom_domain).to receive(:record_certificate_failure!).with(hash_including(error: 'one two'))

        post '/events', event: 'cert_failed', domain: 'shop.example.com', error: "one\r\ntwo"

        expect(last_response.status).to eq(204)
      end

      # Issue #4969: CertMagic retries a failed Let's Encrypt production
      # order on Let's Encrypt staging and reports it under the production
      # issuer. Counting it doubled the failures.
      it 'does not record a retry on the test CA, and returns 204' do
        expect(custom_domain).not_to receive(:record_certificate_failure!)
        allow(OT).to receive(:lw)
        expect(OT).to receive(:lw).with(/retry on the test CA failed .*not counted/)

        post '/events', event: 'cert_failed', domain: 'shop.example.com',
                        error: 'urn:ietf:params:acme:error:caa: CAA forbids ' \
                               '(ca=https://acme-staging-v02.api.letsencrypt.org/directory)',
                        issuers: '[acme-v02.api.letsencrypt.org-directory]'

        expect(last_response.status).to eq(204)
      end

      it 'records a failure on the configured CA' do
        expect(custom_domain).to receive(:record_certificate_failure!)

        post '/events', event: 'cert_failed', domain: 'shop.example.com',
                        error: 'urn:ietf:params:acme:error:caa: CAA forbids ' \
                               '(ca=https://acme-v02.api.letsencrypt.org/directory)',
                        issuers: '[acme-v02.api.letsencrypt.org-directory]'

        expect(last_response.status).to eq(204)
      end

      {
        'missing' => nil,
        'not a number' => 'soon',
        'more than a day old' => ((1_800_000_000 - 90_000) * 1000).to_s,
        'in the future' => ((1_800_000_000 + 3_600) * 1000).to_s,
      }.each do |label, at|
        it "uses the app's clock when the event time is #{label}" do
          expect(custom_domain).to receive(:record_certificate_failure!).with(hash_including(at_ms: now * 1000))

          post '/events', { event: 'cert_failed', domain: 'shop.example.com', error: 'timeout', at: at }.compact

          expect(last_response.status).to eq(204)
        end
      end
    end

    context 'with cert_obtained' do
      it 'records the success and returns 204' do
        expect(custom_domain).to receive(:record_certificate_obtained!).with(at_ms: now * 1000)

        post '/events', event: 'cert_obtained', domain: 'shop.example.com', renewal: 'false'

        expect(last_response.status).to eq(204)
      end
    end

    # Caddy also reports the install's own site names. An error status
    # would make it log every one of their renewals as a failed handler.
    it 'returns 204 and records nothing for a name that is not a custom domain' do
      post '/events', event: 'cert_failed', domain: 'eu.onetimesecret.com', error: 'timeout'
      expect(last_response.status).to eq(204)
    end

    it 'returns 400 for another event' do
      expect(Onetime::CustomDomain).not_to receive(:record_for_display_domain)
      post '/events', event: 'cert_obtaining', domain: 'shop.example.com'
      expect(last_response.status).to eq(400)
    end

    it 'returns 400 without a domain' do
      post '/events', event: 'cert_failed', error: 'timeout'
      expect(last_response.status).to eq(400)
    end

    it 'returns 500 when the write fails' do
      allow(custom_domain).to receive(:record_certificate_failure!).and_raise(Redis::CannotConnectError)
      post '/events', event: 'cert_failed', domain: 'shop.example.com', error: 'timeout'
      expect(last_response.status).to eq(500)
    end

    # Regression (review of !5061): load_by_display_domain answers nil on a
    # datastore error, which read as "not a custom domain".
    it 'returns 500, not a quiet success, when the lookup fails' do
      allow(Onetime::CustomDomain).to receive(:record_for_display_domain).and_raise(Redis::CannotConnectError)
      post '/events', event: 'cert_failed', domain: 'shop.example.com', error: 'timeout'
      expect(last_response.status).to eq(500)
    end

    it 'returns 404 for GET' do
      get '/events', event: 'cert_failed', domain: 'shop.example.com'
      expect(last_response.status).to eq(404)
    end

    # Same gate as the permission endpoint: only a direct local call.
    context 'when not a direct local call' do
      {
        'a remote peer' => { 'REMOTE_ADDR' => '203.0.113.9' },
        'a relayed loopback peer' => { 'REMOTE_ADDR' => '127.0.0.1', 'HTTP_X_FORWARDED_FOR' => '203.0.113.9' },
        'a loopback peer with Forwarded' => { 'REMOTE_ADDR' => '127.0.0.1', 'HTTP_FORWARDED' => 'for=203.0.113.9' },
      }.each do |label, env|
        it "returns 401 for #{label} and records nothing" do
          expect(Onetime::CustomDomain).not_to receive(:record_for_display_domain)
          post '/events', { event: 'cert_failed', domain: 'shop.example.com', error: 'forged' }, env
          expect(last_response.status).to eq(401)
        end
      end
    end
  end

  describe '#domain_allowed?' do
    subject(:application) { described_class.new }

    context 'with nil domain' do
      before do
        allow(Onetime::CustomDomain).to receive(:record_for_display_domain)
          .with('test.com')
          .and_return(nil)
      end

      it 'returns false' do
        result = described_class.domain_allowed?('test.com')
        expect(result).to be false
      end

      it 'returns false even with check_verification: false' do
        result = described_class.domain_allowed?('test.com', check_verification: false)
        expect(result).to be false
      end
    end

    context 'with domain that is not ready' do
      let(:domain) do
        instance_double(Onetime::CustomDomain, ready?: false, serving_authorized?: true, verification_state: :pending)
      end

      before do
        allow(Onetime::CustomDomain).to receive(:record_for_display_domain)
          .and_return(domain)
      end

      it 'returns false with default check_verification' do
        result = described_class.domain_allowed?('test.com')
        expect(result).to be false
      end

      it 'returns true with check_verification: false' do
        result = described_class.domain_allowed?('test.com', check_verification: false)
        expect(result).to be true
      end

      it 'returns false with check_verification: true' do
        result = described_class.domain_allowed?('test.com', check_verification: true)
        expect(result).to be false
      end
    end

    context 'with domain that is ready' do
      let(:domain) { double('CustomDomain', ready?: true, serving_authorized?: true) }

      before do
        allow(Onetime::CustomDomain).to receive(:record_for_display_domain)
          .and_return(domain)
      end

      it 'returns true' do
        result = described_class.domain_allowed?('test.com')
        expect(result).to be true
      end

      it 'returns true with check_verification: false' do
        result = described_class.domain_allowed?('test.com', check_verification: false)
        expect(result).to be true
      end
    end

    context 'when exception occurs' do
      it 'logs at debug and returns false' do
        allow(Onetime::CustomDomain).to receive(:record_for_display_domain)
          .and_raise(StandardError, 'Test error')

        allow(OT).to receive(:ld)
        expect(OT).to receive(:ld).with(/Error checking domain test\.com: StandardError: Test error/)
        result = described_class.domain_allowed?('test.com')
        expect(result).to be false
      end
    end
  end

  describe 'routing' do
    context 'valid endpoint' do
      before do
        allow(Onetime::CustomDomain).to receive(:record_for_display_domain)
          .and_return(double(ready?: true, serving_authorized?: true))
      end

      it 'routes GET /ask' do
        get '/ask', domain: 'example.com'
        expect(last_response.status).not_to eq(404)
      end
    end

    context 'invalid endpoint' do
      it 'returns 404 for unknown paths' do
        get '/invalid'
        expect(last_response.status).to eq(404)
      end

      it 'returns Not Found message' do
        get '/invalid'
        expect(last_response.body).to eq('Not Found')
      end
    end

    context 'wrong HTTP method' do
      it 'returns 404 for POST to /ask' do
        post '/ask', domain: 'example.com'
        expect(last_response.status).to eq(404)
      end
    end
  end
end
