# spec/unit/onetime/application/mount_boundary_guard_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'

# Onetime::Application::MountBoundaryGuard sits in front of Rack::URLMap and
# refuses a request whose normalized path selects a different mount than its
# raw path. The URLMap below is built from stub apps that answer with their
# own location, so every example can tell which mount a passed request
# reached. The locations mirror the production mount table: a root mount, a
# sibling mount (/auth) that the root app also has routes under, and nested
# /api/* mounts with no /api mount of their own.
RSpec.describe Onetime::Application::MountBoundaryGuard do
  subject(:guard) { described_class.new(url_map, locations) }

  let(:locations) do
    %w[/ /auth /billing /api/v2 /api/colonel /api/internal/acme]
  end

  let(:url_map) do
    Rack::URLMap.new(
      locations.to_h do |location|
        [location, ->(env) { [200, { 'x-mount' => location, 'x-path-info' => env['PATH_INFO'] }, [location]] }]
      end,
    )
  end

  # PATH_INFO is set after env_for so the raw spelling reaches the guard
  # byte for byte: URI parsing would reject a literal backslash and could
  # rewrite other spellings.
  def call_with(path, method: 'GET')
    env              = Rack::MockRequest.env_for('/', method: method)
    env['PATH_INFO'] = path
    guard.call(env)
  end

  def mount_reached(path)
    status, headers, = call_with(path)
    status == 200 ? headers['x-mount'] : status
  end

  describe 'paths that pass' do
    {
      '/' => '/',
      '' => '/',
      '/auth/login' => '/auth',
      '/auth' => '/auth',
      '//auth/login' => '/auth',
      '/auth/' => '/auth',
      '/api/v2/secret/abc123' => '/api/v2',
      '/api/colonel/stats' => '/api/colonel',
      '/api/internal/acme/ask' => '/api/internal/acme',
      '/secret/abc123' => '/',
      '/billing/plans' => '/billing',
    }.each do |path, mount|
      it "routes #{path.inspect} to #{mount}" do
        expect(mount_reached(path)).to eq(mount)
      end
    end

    # Encoded slashes and dot segments that stay inside the mount the raw
    # path already selects. These carry no mount change, so the guard leaves
    # them to the application's own normalization and routing.
    context 'with an encoded slash or dot segment inside the selected mount' do
      {
        '/health%2Fadvanced' => '/',
        '/colonel%2Fsettings' => '/',
        '/secret/a%2fb' => '/',
        '/help/../feedback' => '/',
        '/help/%2e%2e/feedback' => '/',
        '/%66eedback' => '/',
        '/api/v2/secret/a%2Fb' => '/api/v2',
        '/api/v2/./status' => '/api/v2',
        '/auth/./login' => '/auth',
        '/auth/x/../login' => '/auth',
        '/auth/reset-password/abc%2Fdef' => '/auth',
        '/secret/%zz' => '/',
      }.each do |path, mount|
        it "routes #{path.inspect} to #{mount}" do
          expect(mount_reached(path)).to eq(mount)
        end
      end
    end

    it 'hands the application the raw PATH_INFO, unchanged' do
      _, headers, = call_with('/secret/a%2fb')
      expect(headers['x-path-info']).to eq('/secret/a%2fb')
    end
  end

  describe 'paths whose normalized form selects another mount' do
    [
      '/auth%2flogin',
      '/auth%2Flogin',
      '/./auth/login',
      '/x/../auth/login',
      '/%2e%2e/auth/login',
      '/%2E%2E/auth/login',
      '/%61uth/login',
      '/au%FFth/login',
      '/auth%5clogin',
      '/auth%5Clogin',
      '/auth\\login',
      '/x\\..\\auth/login',
      '/api%2fv2/secret/abc123',
      '/api/v2%2f..%2fcolonel/stats',
      '/api/v2/../../auth/login',
      '/auth/../secret/abc123',
      '/auth/..%2fcolonel',
      '/billing/../auth/login',
      '/%252e%252e/auth/login',
      # Rack::UTF8Sanitizer drops the NUL and decodes the unreserved escape
      # the first round of decoding exposes.
      '/au%00th/login',
      '/auth%%32%66login',
      '/%%36%31uth/login',
      '/api/v2/../col%00onel/stats',
    ].each do |path|
      it "refuses #{path.inspect} with 400 before any application runs", :aggregate_failures do
        status, headers, body = call_with(path, method: 'POST')

        expect(status).to eq(400)
        expect(headers).not_to have_key('x-mount')
        expect(body.to_a.join).to eq('Bad Request')
      end
    end
  end

  describe 'paths the guard cannot decode' do
    # Rack::URLMap itself raises on a UTF-8-tagged PATH_INFO with an invalid
    # byte, so these examples put a plain app behind the guard: what is under
    # test is that the guard's own normalization and mount probe do not raise.
    let(:url_map) { ->(_env) { [200, {}, ['passed']] } }

    it 'passes a UTF-8-tagged path with an invalid byte without raising' do
      path = (+"/secret/\xFF").force_encoding(Encoding::UTF_8)

      expect(call_with(path).first).to eq(200)
    end

    it 'passes a binary path with an invalid byte without raising' do
      expect(call_with((+"/auth/\xFF").b).first).to eq(200)
    end

    it 'refuses an invalid-byte path that normalizes onto another mount' do
      path = (+"/x/%2e%2e/au\xFFth/login").force_encoding(Encoding::UTF_8)

      expect(call_with(path).first).to eq(400)
    end
  end

  describe 'paths PathForms cannot judge' do
    # Each invalid byte becomes a nine-byte escape under UTF8Sanitizer, so a
    # crafted path can grow every round; it is refused, not judged on a
    # partial list of forms.
    it 'refuses a path whose forms exceed the byte budget' do
      expect(call_with("/#{'%FF' * 1300}%00").first).to eq(400)
    end

    it 'refuses a path longer than any route' do
      expect(call_with("/secret/#{'a' * 5000}").first).to eq(400)
    end

    it 'refuses when a normalizer raises, and logs it as an error' do
      allow(Onetime::Application::PathForms).to receive(:forms).and_raise(ArgumentError, 'boom')
      logger = instance_double(SemanticLogger::Logger, error: nil, info: nil)
      allow(guard).to receive(:http_logger).and_return(logger)

      expect(call_with('/secret/abc').first).to eq(400)
      expect(logger).to have_received(:error).with('Path normalization failed', hash_including(message: 'boom'))
    end
  end

  describe 'without a root mount' do
    let(:locations) { %w[/auth /api/v2] }

    it 'refuses a path that normalizes onto a mount from no mount at all' do
      expect(call_with('/x/../auth/login').first).to eq(400)
    end

    it 'leaves an unmapped path to URLMap' do
      expect(call_with('/nothing-here').first).to eq(404)
    end
  end
end
