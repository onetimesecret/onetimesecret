# apps/internal/acme/spec/application_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'rack/test'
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
             ready?: false, serving_authorized?: true)
    end

    # Rack::Test defaults REMOTE_ADDR to 127.0.0.1, so LocalhostOnly
    # allows requests through without additional setup.

    context 'with verified domain' do
      before do
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain)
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
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain)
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
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain)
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
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain)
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

    context 'when database error occurs' do
      before do
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain)
          .and_raise(StandardError, 'Database connection failed')
      end

      it 'logs the error' do
        expect(OT).to receive(:le).with(/Error checking domain/)
        get '/ask', domain: 'error.example.com'
      end

      it 'returns 403 Forbidden (fail closed)' do
        allow(OT).to receive(:le)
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
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain)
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
        expect(Onetime::CustomDomain).not_to receive(:load_by_display_domain)
        get '/ask', { domain: 'example.com' }, 'REMOTE_ADDR' => '127.0.0.1', 'HTTP_X_FORWARDED_FOR' => '203.0.113.9'
      end

      it 'ignores a blank forwarding header' do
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
    end
  end

  describe '#domain_allowed?' do
    subject(:application) { described_class.new }

    context 'with nil domain' do
      before do
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain)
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
      let(:domain) { double('CustomDomain', ready?: false, serving_authorized?: true) }

      before do
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain)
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
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain)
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
      it 'logs error and returns false' do
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain)
          .and_raise(StandardError, 'Test error')

        expect(OT).to receive(:le).with(/Error checking domain/)
        result = described_class.domain_allowed?('test.com')
        expect(result).to be false
      end
    end
  end

  describe 'routing' do
    context 'valid endpoint' do
      before do
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain)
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
