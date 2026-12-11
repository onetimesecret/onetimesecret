# apps/web/core/spec/controllers/page_feedback_redirect_spec.rb
#
# frozen_string_literal: true

# GET /feedback after the feedback feature was removed (!5028).
#
# On the canonical domain, with a contact page configured (CONTACT_URL), old
# links to /feedback get a temporary redirect to that page. Everything else
# is Not Found: no contact page, a contact value that cannot be redirected
# to, and every non-canonical host (custom domains above all).
#
# Run: tests/lanes/run unit --only apps/web/core/spec/controllers/page_feedback_redirect_spec.rb

require 'spec_helper'

require_relative '../../controllers/page'

RSpec.describe Core::Controllers::Page do
  subject(:controller) { described_class.new(request, response) }

  let(:domain_strategy) { :canonical }
  let(:domains_enabled) { true }
  let(:contact_url) { 'https://help.example.com/intake/support' }
  let(:env) { { 'onetime.domain_strategy' => domain_strategy } }
  let(:request_host) { 'ots.example.com' }
  let(:request) { double('Request', locale: 'en', params: {}, env: env, host: request_host, scheme: 'http') }
  let(:response) { Rack::Response.new }
  let(:not_found_view) { double('VuePoint', render: '<html>spa</html>', add_error: nil) }

  before do
    features = Onetime::Runtime.features.with(domains_enabled: domains_enabled)
    allow(Onetime::Runtime).to receive(:features).and_return(features)
    allow(Onetime::Config).to receive(:site_contact_url).and_return(contact_url)
    allow(Core::Views::VuePoint).to receive(:new).and_return(not_found_view)
    allow(Onetime::Utils::CanonicalHosts).to receive(:normalized_hosts)
      .and_return(['ots.example.com', 'links.example.net'])
  end

  shared_examples 'a temporary redirect to' do |expected|
    it "redirects to #{expected}" do
      controller.feedback_redirect

      expect(response.status).to eq(302)
      expect(response['location']).to eq(expected)
      expect(response['cache-control']).to eq('no-store')
    end
  end

  shared_examples 'not found' do
    it 'answers 404 with the app shell and no redirect' do
      controller.feedback_redirect

      expect(response.status).to eq(404)
      expect(response['location']).to be_nil
      expect(Array(response.body).join).to eq('<html>spa</html>')
    end
  end

  describe '#feedback_redirect' do
    context 'on the canonical domain with an absolute contact URL' do
      include_examples 'a temporary redirect to', 'https://help.example.com/intake/support'
    end

    context 'on the canonical domain with a site-relative contact path' do
      let(:contact_url) { '/contact' }

      include_examples 'a temporary redirect to', '/contact'
    end

    context 'on the canonical domain with no contact URL' do
      let(:contact_url) { nil }

      include_examples 'not found'
    end

    context 'with custom domains disabled' do
      let(:domains_enabled) { false }

      context 'when the resolved public host matches the canonical hostname' do
        let(:env) do
          super().merge(
            'onetime.display_domain' => 'ots.example.com:8443',
            Rack::DetectHost.result_field_name => 'ots.example.com',
            'HTTP_HOST' => 'origin.example.net',
          )
        end

        include_examples 'a temporary redirect to', 'https://help.example.com/intake/support'
      end

      context 'with an explicitly configured IPv6 authority' do
        let(:canonical_authority) { '[0:0:0:0:0:0:0:1]:3000' }
        let(:request_authority) { '[::1]:3000' }
        let(:request_host) { '[::1]' }

        let(:env) do
          super().merge(
            'onetime.display_domain' => canonical_authority,
            'HTTP_HOST' => request_authority,
          )
        end

        before do
          allow(Onetime::Utils::CanonicalHosts).to receive(:normalized_hosts)
            .and_return(['0:0:0:0:0:0:0:1'])
        end

        include_examples 'a temporary redirect to', 'https://help.example.com/intake/support'

        context 'when the contact URL returns to the same IPv6 host' do
          let(:contact_url) { 'http://[0:0:0:0:0:0:0:1]:3000/feedback' }

          include_examples 'not found'
        end

        context 'when the configured port has leading zeroes' do
          let(:canonical_authority) { '[::1]:03000' }

          include_examples 'a temporary redirect to', 'https://help.example.com/intake/support'
        end

        context 'when the browser omits the default port' do
          let(:canonical_authority) { '[::1]:80' }
          let(:request_authority) { '[::1]' }

          include_examples 'a temporary redirect to', 'https://help.example.com/intake/support'
        end

        context 'when the port differs' do
          let(:request_authority) { '[::1]:4000' }

          include_examples 'not found'
        end
      end
    end

    # Onetime::Config.site_contact_url answers nil for a leftover
    # CONTACT_URL=/feedback (spec/unit/onetime/config_spec.rb; the nil case
    # above is its effect). These other spellings of the route get past it
    # and would redirect /feedback to itself.
    [
      '/feedback#top',
      '/feedback/#top',
      '/%66eedback',
      '/FEEDBACK',
      'https://ots.example.com/feedback',
      'https://ots.example.com/feedback/?src=footer',
      'https://ots.example.com/%66eedback',
      # Dot segments: the browser resolves these to /feedback.
      '/help/../feedback',
      '/help/%2e%2e/feedback',
      '/./feedback',
      'https://ots.example.com/help/../feedback',
      # Other names for this installation.
      'https://www.ots.example.com/feedback',
      'https://OTS.example.com/feedback',
      'https://links.example.net/feedback',
    ].each do |looping|
      context "on the canonical domain with the contact value #{looping.inspect}" do
        let(:contact_url) { looping }

        include_examples 'not found'
      end
    end

    [
      '/feedback-form',
      '/help/feedback',
      'https://help.example.com/feedback/new',
      '/feedback/../contact',
      # An independent support site may well live at /feedback.
      'https://support.example.com/feedback',
      'https://support.example.com/help/../feedback',
    ].each do |kept|
      context "on the canonical domain with the contact value #{kept.inspect}" do
        let(:contact_url) { kept }

        include_examples 'a temporary redirect to', kept
      end
    end

    [
      'mailto:support@example.com',
      '//evil.example/contact',
      'javascript:alert(1)',
      'help.example.com/contact',
      "https://help.example.com/a\r\nset-cookie: x=1",
      "/contact\r\nset-cookie: x=1",
      '/\\evil.example/contact',
      'https://help.example.com\\@evil.example/',
      "/contact\tpage",
      '/contact page',
      "/contact\u0000",
      "https://help.example.com/a\u007f",
      'https://',
      'https:///ots.example.com/feedback',
      'https://?contact=true',
    ].each do |unusable|
      context "on the canonical domain with the contact value #{unusable.inspect}" do
        let(:contact_url) { unusable }

        include_examples 'not found'
      end
    end

    [:custom, :subdomain, :invalid, nil].each do |strategy|
      context "when the domain strategy is #{strategy.inspect}" do
        let(:domain_strategy) { strategy }

        include_examples 'not found'

        it 'does not read the contact URL' do
          controller.feedback_redirect

          expect(Onetime::Config).not_to have_received(:site_contact_url)
        end
      end
    end
  end
end
