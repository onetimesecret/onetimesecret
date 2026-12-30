# spec/unit/onetime/application/api_disabled_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'climate_control'

# The switch behind API_ENABLED=false (site.interface.api.enabled): which
# mounts it takes out of service, and what the mounts that replace them
# answer. The mounted applications under both auth modes are covered in
# spec/integration/{simple,full}/api_disabled_spec.rb.
RSpec.describe Onetime::Application::ApiDisabled do
  def conf_with(api)
    Onetime::Config.wrap({ 'site' => { 'interface' => { 'api' => api } } })
  end

  describe 'the shipped configuration' do
    def resolved_api(env)
      ClimateControl.modify(env) do
        path = File.join(Onetime::HOME, 'etc/defaults/config.defaults.yaml')
        YAML.safe_load(ERB.new(File.read(path)).result, permitted_classes: [Symbol], aliases: true)
          .dig('site', 'interface', 'api', 'enabled')
      end
    end

    it 'resolves API_ENABLED=false to false, and anything else to true', :aggregate_failures do
      expect(resolved_api('API_ENABLED' => 'false')).to be(false)
      expect(resolved_api('API_ENABLED' => 'true')).to be(true)
      expect(resolved_api('API_ENABLED' => nil)).to be(true)
    end
  end

  describe '.active?' do
    {
      { 'enabled' => false } => true,
      { 'enabled' => true } => false,
      { 'enabled' => nil } => false,
      {} => false,
      nil => false,
    }.each do |api, expected|
      it "is #{expected} for site.interface.api = #{api.inspect}" do
        allow(Onetime).to receive(:conf).and_return(conf_with(api))
        expect(described_class.active?).to be(expected)
      end
    end

    it 'is false before the configuration is loaded' do
      allow(Onetime).to receive(:conf).and_return(nil)
      expect(described_class.active?).to be(false)
    end
  end

  describe '.apply' do
    let(:mounts) do
      %w[/ /auth /billing /apiculture /api/v1 /api/v2 /api/v3 /api/account /api/colonel /api/domains
         /api/incoming /api/invite /api/organizations /api/added-later /api/internal/acme].to_h { |path| [path, path] }
    end

    it 'keeps every mount while the API is enabled' do
      allow(described_class).to receive(:active?).and_return(false)
      expect(described_class.apply(mounts)).to eq(mounts)
    end

    it 'takes v1 and v2 out of service and keeps what the web UI uses' do
      allow(described_class).to receive(:active?).and_return(true)
      expect(mounts.keys - described_class.apply(mounts).keys).to eq(%w[/api/v1 /api/v2])
    end
  end

  describe 'mounted behind MountBoundaryGuard' do
    subject(:stack) { Onetime::Application::MountBoundaryGuard.new(Rack::URLMap.new(apps), apps.keys) }

    let(:apps) do
      served = %w[/ /api/v3 /api/account].to_h do |location|
        [location, ->(_env) { [200, { 'x-mount' => location }, [location]] }]
      end
      served.merge(described_class::LOCATIONS.to_h { |location| [location, described_class.new] })
    end

    # PATH_INFO is set after env_for so the raw spelling arrives unchanged.
    def call_with(path, method: 'GET')
      env              = Rack::MockRequest.env_for('/', method: method)
      env['PATH_INFO'] = path
      stack.call(env)
    end

    %w[
      /api/v1 /api/v1/status /api/v2/status/ /api/v2/secret/conceal //api//v2//status
      /api/v2/%73tatus /api/v2/./status /api/v2/unknown /api/v2/%zz
    ].each do |path|
      it "answers 404 for #{path}", :aggregate_failures do
        status, headers, body = call_with(path)
        expect(status).to eq(404)
        expect(headers).to include('content-type' => 'application/json; charset=utf-8', 'cache-control' => 'private, no-store')
        expect(JSON.parse(body.join)).to eq(
          'error' => 'The API is disabled on this instance', 'error_type' => 'ApiDisabled', 'code' => 'API_DISABLED',
        )
      end
    end

    %w[GET POST PUT PATCH DELETE OPTIONS TRACE PROPFIND].each do |method|
      it "answers 404 to #{method}" do
        expect(call_with('/api/v2/secret/conceal', method: method).first).to eq(404)
      end
    end

    it 'answers HEAD with the same status and length and no body', :aggregate_failures do
      status, headers, body = call_with('/api/v2/status', method: 'HEAD')
      expect(status).to eq(404)
      expect(headers['content-length']).to eq(described_class::BODY.bytesize.to_s)
      expect(body).to eq([])
    end

    {
      '/' => '/',
      '/api/v20/status' => '/',
      '/secret/api/v1' => '/',
      '/api/v3/guest/secret/conceal' => '/api/v3',
      '/api/account/' => '/api/account',
    }.each do |path, mount|
      it "leaves #{path} to #{mount}" do
        status, headers, = call_with(path)
        expect([status, headers['x-mount']]).to eq([200, mount])
      end
    end

    # A spelling that selects one mount raw and another normalized keeps the
    # guard's 400: it reaches neither application.
    %w[/api%2fv2/status /%61pi/v2/status /x/../api/v2/status /api/v3/../v2/status].each do |path|
      it "keeps the 400 refusal for #{path}" do
        expect(call_with(path).first).to eq(400)
      end
    end

    it 'does not log the path, which can carry a secret key', :aggregate_failures do
      logged = []
      logger = instance_double(SemanticLogger::Logger)
      allow(logger).to receive(:info) { |*args| logged << args }
      allow_any_instance_of(described_class).to receive(:http_logger).and_return(logger)
      call_with('/api/v1/secret/s3cretkey')
      expect(logged.size).to eq(1)
      expect(logged.inspect).not_to include('s3cretkey')
    end
  end

  # The routes that stay name these strategies, so both have to be registered.
  describe 'API credentials on the routes that stay' do
    let(:strategies) { {} }
    let(:router) { instance_double(Otto) }

    before do
      allow(described_class).to receive(:active?).and_return(true)
      allow(router).to receive(:add_auth_strategy) { |name, strategy| strategies[name] = strategy }
    end

    it 'registers the refusing stand-in for API keys' do
      Onetime::Application::AuthStrategies.register_basic_auth(router)
      expect(strategies.keys).to eq(['basicauth'])
      expect(strategies['basicauth']).to be_a(Onetime::Application::AuthStrategies::DisabledAuthStrategy)
    end

    it 'verifies no bearer token, also with PASETO enabled', :aggregate_failures do
      allow(Onetime.auth_config).to receive(:paseto_enabled?).and_return(true)
      expect(Onetime::Paseto::AccessToken).not_to receive(:verify)
      Onetime::Application::AuthStrategies.register_paseto_auth(router)
      result = strategies['pasetoauth'].authenticate({ 'HTTP_AUTHORIZATION' => 'Bearer v4.public.abc' }, 'pasetoauth')
      expect(result).to be_a(Otto::Security::Authentication::AuthFailure)
      expect(result.terminal?).to be(false)
    end
  end
end
