# spec/unit/onetime/log_line_paths_spec.rb
#
# frozen_string_literal: true

# On link routes the request path is the credential: /secret/:key,
# /receipt/:key, /sso-link-confirm/:token. The request logger redacts it;
# the log lines that the app writes itself are pinned here.

require 'spec_helper'
require 'rack/mock'
require 'onetime/middleware/identity_resolution'
require_relative '../../../apps/web/auth/lib/logging'

RSpec.describe 'request paths in log lines' do
  let(:key) { 'k3yabcdef0123456789abcdef0123456789' }

  describe 'Auth::Logging' do
    let(:logged) { [] }
    let(:logger) do
      instance_double(SemanticLogger::Logger).tap do |double|
        [:debug, :info, :warn, :error].each do |level|
          allow(double).to receive(level) { |_message, payload| logged << payload }
        end
      end
    end

    before { allow(Onetime).to receive(:get_logger).with('Auth').and_return(logger) }

    {
      log_auth_event: ->(payload) { Auth::Logging.log_auth_event(:active_session_revoked, log_metric: true, **payload) },
      log_operation: ->(payload) { Auth::Logging.log_operation(:sync_session, **payload) },
      log_error: ->(payload) { Auth::Logging.log_error(:unhandled_exception, **payload) },
      log_metric: ->(payload) { Auth::Logging.log_metric(:duration, value: 1, **payload) },
    }.each do |entry_point, emit|
      it "#{entry_point} redacts the token in every path field", :aggregate_failures do
        emit.call(
          path: "/sso-link-confirm/#{key}",
          path_info: "/link-sso/#{key}",
          request_path: "/auth/%73so-link-confirm/#{key}",
        )

        expect(logged).not_to be_empty
        expect(logged.to_s).not_to include(key)
        expect(logged).to all(include(path: '/sso-link-confirm/[REDACTED]'))
      end
    end

    it 'leaves other paths and other values as they are', :aggregate_failures do
      Auth::Logging.log_auth_event(:active_session_revoked, path: '/active-sessions', route: :login, reason: nil)
      Auth::Logging.log_auth_event(:active_session_revoked, path: nil)

      expect(logged.first).to include(path: '/active-sessions', route: :login, reason: nil)
      expect(logged.last).to include(path: nil)
    end

    it 'does not change the payload of the caller' do
      payload = { path: "/link-sso/#{key}" }

      Auth::Logging.log_auth_event(:active_session_revoked, **payload)

      expect(payload[:path]).to eq("/link-sso/#{key}")
    end
  end

  describe Onetime::Middleware::IdentityResolution do
    it 'redacts the key on the anonymous identity line, mount prefix included', :aggregate_failures do
      lines  = []
      logger = instance_double(SemanticLogger::Logger)
      allow(logger).to receive(:debug) { |*args| lines << args }
      env    = Rack::MockRequest.env_for(
        "/receipt/#{key}",
        'SCRIPT_NAME' => '/api/v2',
        'PATH_INFO' => "/receipt/#{key}",
      )

      described_class.new(->(_env) { [200, {}, []] }, logger: logger).call(env)

      expect(lines.to_s).to include('/api/v2/receipt/[REDACTED]')
      expect(lines.to_s).not_to include(key)
    end
  end

  describe Onetime::ErrorHandler do
    def request(path, method: 'GET', **headers)
      Rack::Request.new(Rack::MockRequest.env_for(path, method: method, **headers))
    end

    it 'redacts the key in the request context', :aggregate_failures do
      expect(described_class.safe_request_context(request("/secret/#{key}"))[:path]).to eq('/secret/[REDACTED]')
      expect(described_class.safe_request_context(request('/api/v2/secret/conceal', method: 'POST'))[:path])
        .to eq('/api/v2/secret/conceal')
    end

    it 'redacts keys in header values that carry an address', :aggregate_failures do
      headers = described_class.http_headers_from(
        'HTTP_REFERER' => "https://example.com/secret/#{key}",
        'HTTP_X_ORIGINAL_URL' => "/receipt/#{key}/burn",
        'HTTP_ACCEPT' => 'text/html, */*;q=0.8',
        'HTTP_USER_AGENT' => 'Mozilla/5.0 (X11; Linux x86_64) Gecko/20100101 Firefox/140.0',
      )

      expect(headers['HTTP_REFERER']).to eq('https://example.com/secret/[REDACTED]')
      expect(headers['HTTP_X_ORIGINAL_URL']).to eq('/receipt/[REDACTED]/burn')
      expect(headers['HTTP_ACCEPT']).to eq('text/html, */*;q=0.8')
      expect(headers['HTTP_USER_AGENT']).to eq('Mozilla/5.0 (X11; Linux x86_64) Gecko/20100101 Firefox/140.0')
    end

    it 'drops the query of a header value that is an address', :aggregate_failures do
      headers = described_class.http_headers_from(
        'HTTP_X_ORIGINAL_URL' => "/email-login?key=#{key}",
        'HTTP_X_FORWARDED_URI' => "/signin?redirect=%2Finvite%2F#{key}",
        'HTTP_REFERER' => "https://example.com/reset-password?key=#{key}",
        'HTTP_X_NOTE' => 'ready? yes',
      )

      expect(headers.to_s).not_to include(key)
      expect(headers['HTTP_X_ORIGINAL_URL']).to eq('/email-login?[REDACTED]')
      expect(headers['HTTP_X_NOTE']).to eq('ready? yes')
    end

    it 'does not raise for a header with invalid bytes' do
      headers = described_class.http_headers_from('HTTP_REFERER' => "/secret/\xFF#{key}")

      expect(headers['HTTP_REFERER']).not_to include(key)
    end

    it 'takes the id from a captured event, and nil from a dropped one', :aggregate_failures do
      event = Struct.new(:event_id, :request).new('0123abcd', "/secret/#{key}")

      expect(described_class.sentry_event_id(event)).to eq('0123abcd')
      expect(described_class.sentry_event_id(nil)).to be_nil
    end

    it 'logs the id of a captured event, not the event', :aggregate_failures do
      event  = Struct.new(:event_id, :request).new('0123abcd', "/secret/#{key}")
      lines  = []
      logger = instance_double(SemanticLogger::Logger, error: nil)
      allow(logger).to receive(:debug) { |*args| lines << args }
      allow(described_class).to receive(:app_logger).and_return(logger)
      stub_const('Sentry', double('Sentry', initialized?: true, capture_exception: event))

      described_class.send(:capture_error, 'some_hook', StandardError.new('boom'), {})

      expect(lines.to_s).to include('0123abcd')
      expect(lines.to_s).not_to include(key)
    end
  end
end
