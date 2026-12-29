# spec/unit/docker/full_compose_client_address_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'erb'
require 'otto'
require 'yaml'

# In the full Compose stack every request reaches the app from the proxy
# service. The app has to take the client address from that proxy, or all
# visitors share one address and with it each limit per address. That needs
# three files to agree: the compose file turns proxy trust on, the default
# config reads the variable, and the Caddyfile sends one address that the
# client did not choose. tools/testsuite/test_caddy_client_address.py runs the
# Caddyfile in a real Caddy.
RSpec.describe 'client address in the full Compose stack' do
  repo_root = File.expand_path('../../..', __dir__)

  let(:services) do
    YAML.safe_load_file(File.join(repo_root, 'docker/compose/docker-compose.full.yml')).fetch('services')
  end
  let(:caddyfile) { File.read(File.join(repo_root, 'etc/examples/Caddyfile-example')) }

  # What compose sets when neither the shell nor .env has the variable.
  def compose_default(service, name)
    line = services.fetch(service).fetch('environment').find { |entry| entry.start_with?("#{name}=") }
    line && line[/\A#{name}=\$\{#{name}:-(.*)\}\z/, 1]
  end

  # The client address that the app resolves with the shipped config and the
  # given TRUSTED_PROXY_ENABLED, for a request that came through the proxy.
  define_method(:resolved_address) do |enabled, forwarded_for|
    template                          = File.read(File.join(repo_root, 'etc/defaults/config.defaults.yaml'))
    settings                          = ENV.to_h.reject { |key, _| key.start_with?('TRUSTED_PROXY_', 'GEO_') }
    settings['TRUSTED_PROXY_ENABLED'] = enabled unless enabled.nil?
    stub_const('ENV', settings)
    config                            = YAML.safe_load(ERB.new(template).result, permitted_classes: [Symbol], aliases: true)
    allow(OT).to receive(:conf).and_return(OT::Config.wrap(config))

    seen  = nil
    app   = ->(env) {
      seen = env['otto.client_ip']
      [200, {}, []]
    }
    mount = Otto::Security::Middleware::IPPrivacyMiddleware.new(
      app, Onetime::Application::MiddlewareStack.ip_privacy_security_config
    )
    mount.call('REMOTE_ADDR' => '172.18.0.4', 'HTTP_X_FORWARDED_FOR' => forwarded_for)
    seen
  end

  it 'gives two visitors behind the proxy two addresses' do
    enabled = compose_default('app', 'TRUSTED_PROXY_ENABLED')

    expect(resolved_address(enabled, '203.0.113.42')).to eq('203.0.113.0')
    expect(resolved_address(enabled, '198.51.100.7')).to eq('198.51.100.0')
  end

  it 'lets clients reach the app through the proxy only' do
    expect(services.fetch('app')).not_to have_key('ports')
  end

  it 'has the proxy overwrite the headers that name the client' do
    expect(caddyfile).to match(/^\s+header_up X-Forwarded-For \{client_ip\}$/)
    expect(caddyfile).to match(/^\s+header_up X-Real-IP \{client_ip\}$/)
  end

  it 'keys each rate limit of the proxy on the client' do
    zones = caddyfile.scan(/^\s+zone \w+ \{$/)

    expect(zones).not_to be_empty
    expect(caddyfile.scan(/^\s+key (\S+)$/).flatten).to eq(['{client_ip}'] * zones.size)
  end

  it 'trusts no peer of the proxy but loopback unless the operator lists one' do
    defaults = caddyfile.scan(/\{\$CADDY_TRUSTED_PROXIES:([^}]*)\}/).flatten

    expect(defaults).to eq(['127.0.0.1/32 ::1/128'] * 2)
    expect(compose_default('proxy', 'CADDY_TRUSTED_PROXIES')).to eq(defaults.first)
    expect(caddyfile.scan(/^\s+trusted_proxies (.*)$/).flatten)
      .to eq(['static {$CADDY_TRUSTED_PROXIES:127.0.0.1/32 ::1/128}'])
  end
end
