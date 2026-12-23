# try/integration/middleware/domain_strategy/configured_hosts_try.rb
#
# frozen_string_literal: true

# Configured hosts are matched by name (ADR-054).
#
# The Public Suffix List decides registrable-domain boundaries for FOREIGN
# hosts. A host the operator configured (site.host,
# features.domains.default, features.domains.link_domains) is known by name,
# so a special-use name (`localhost`, `*.localhost`, `*.test`, `*.example`,
# `*.local`, `*.home.arpa`, `*.internal`) or an IP literal is accepted and
# matched exactly, with subdomains for anchor names. A malformed or unknown
# name still fails.
#
# QA Garden gate 4, case-domains-on-localhost (v0.27.0-rc1): simple mode,
# DOMAINS_ENABLED=true, HOST=localhost classified every request :invalid.

require_relative '../../../support/test_helpers'

require 'middleware/detect_host'
require 'onetime/middleware/domain_strategy'

# Setup
OT.boot! :test, false

@strategy_class = Onetime::Middleware::DomainStrategy
@parser         = @strategy_class::Parser
@chooser        = @strategy_class::Chooserator
@configured     = @strategy_class::ConfiguredHost

def create_app
  ->(_env) { [200, {}, ['OK']] }
end

def configure_with(site_host:, default: nil, link_domains: nil)
  @strategy_class.reset!
  @strategy_class.configure(enabled: true, default: default, link_domains: link_domains, site_host: site_host)
  Onetime::Runtime.features = Onetime::Runtime.features.with(domains_enabled: true)
end

def call_middleware(env)
  middleware  = @strategy_class.new(create_app)
  # #new re-reads the config; put the configured state back.
  configure_with(**@current)
  _, headers, = middleware.call(env)
  [headers['O-Domain-Strategy'], headers['O-Display-Domain']]
end

# Rack::DetectHost in front of the strategy, as the application mounts them.
# REMOTE_ADDR is loopback unless the case says otherwise, so the peer counts
# as a trusted proxy and X-Forwarded-Host is read.
def call_stack(env)
  strategy    = @strategy_class.new(create_app)
  configure_with(**@current)
  stack       = Rack::DetectHost.new(strategy, logger: Logger.new(IO::NULL))
  _, headers, = stack.call({ 'REMOTE_ADDR' => '127.0.0.1' }.merge(env))
  [headers['O-Domain-Strategy'], headers['O-Display-Domain']]
end

# -- Parser.parse_configured --

## A PSL name parses to a PublicSuffix::Domain, as Parser.parse does
@parser.parse_configured('Example.com:443').class
#=> PublicSuffix::Domain

## localhost (with a port) parses to a ConfiguredHost named by its host
@parser.parse_configured('localhost:3000')
#=> Onetime::Middleware::DomainStrategy::ConfiguredHost.new(name: 'localhost')

## Special-use suffixes the PSL does not list each parse to a ConfiguredHost
%w[app.localhost onetime.test acme.example printer.local ots.internal].map do |host|
  @parser.parse_configured(host).class
end.uniq
#=> [Onetime::Middleware::DomainStrategy::ConfiguredHost]

## home.arpa is on the PSL, so it parses as a PublicSuffix::Domain and gets the PSL arms
@parser.parse_configured('nas.home.arpa').class
#=> PublicSuffix::Domain

## An IPv4 literal parses to a ConfiguredHost
@parser.parse_configured('127.0.0.1:3000').name
#=> '127.0.0.1'

## A typo with an unknown TLD still raises
begin
  @parser.parse_configured('go.acme.cmo')
  :parsed
rescue PublicSuffix::DomainInvalid
  :raised
end
#=> :raised

## A malformed name still raises
begin
  @parser.parse_configured('bad_host.test')
  :parsed
rescue PublicSuffix::DomainInvalid
  :raised
end
#=> :raised

## A bare special-use TLD other than localhost is not a host
@parser.special_use?('test')
#=> false

# -- Classification against a configured localhost --

## configure accepts localhost as the primary and keeps domains enabled
configure_with(site_host: 'localhost:3000')
[@strategy_class.domains_enabled?, @strategy_class.canonical_domains_parsed.map(&:name)]
#=> [true, ['localhost']]

## localhost is an anchor
@strategy_class.anchor_domains_parsed.map(&:name)
#=> ['localhost']

## localhost classifies :canonical
@chooser.choose_strategy(
  'localhost:3000',
  @strategy_class.canonical_domains_parsed,
  anchor_domains: @strategy_class.anchor_domains_parsed,
)
#=> :canonical

## A subdomain of the localhost anchor classifies :subdomain
@chooser.choose_strategy(
  'acme.localhost:3000',
  @strategy_class.canonical_domains_parsed,
  anchor_domains: @strategy_class.anchor_domains_parsed,
)
#=> :subdomain

## A special-use name nobody configured still classifies nil (:invalid)
@chooser.choose_strategy(
  'other.test',
  @strategy_class.canonical_domains_parsed,
  anchor_domains: @strategy_class.anchor_domains_parsed,
)
#=> nil

## A name that only ends in the same letters is not a subdomain
@chooser.choose_strategy(
  'evillocalhost',
  @strategy_class.canonical_domains_parsed,
  anchor_domains: @strategy_class.anchor_domains_parsed,
)
#=> nil

## canonical_host? agrees with classification
[@strategy_class.canonical_host?('LOCALHOST:3000'), @strategy_class.canonical_host?('acme.localhost')]
#=> [true, false]

## canonical_without_lookup? matches the configured name
@chooser.canonical_without_lookup?(
  'localhost',
  @strategy_class.canonical_domains_parsed,
  anchor_domains: @strategy_class.anchor_domains_parsed,
)
#=> true

# -- A link pool member must be a public name --

## A special-use link pool member is skipped: links go to other people
configure_with(site_host: 'example-app.com', link_domains: ['links.test', 'go.example-app.com'])
[@strategy_class.canonical_domains_parsed.map(&:name), @strategy_class.link_domains]
#=> [['example-app.com', 'go.example-app.com'], ['go.example-app.com']]

## The skipped pool member is not served
@chooser.choose_strategy(
  'links.test',
  @strategy_class.canonical_domains_parsed,
  anchor_domains: @strategy_class.anchor_domains_parsed,
)
#=> nil

## A pool member that is also the special-use anchor keeps the anchor's match
configure_with(site_host: 'localhost:3000', link_domains: ['localhost'])
[@strategy_class.canonical_domains_parsed.map(&:name).uniq, @strategy_class.link_domains]
#=> [['localhost'], ['localhost']]

## A special-use default beside a PSL site.host: both anchors match by their own rule
configure_with(site_host: 'example-app.com', default: 'onetime.test')
[@chooser.choose_strategy(
  'onetime.test',
  @strategy_class.canonical_domains_parsed,
  anchor_domains: @strategy_class.anchor_domains_parsed,
),
 @chooser.choose_strategy(
   'acme.onetime.test',
   @strategy_class.canonical_domains_parsed,
   anchor_domains: @strategy_class.anchor_domains_parsed,
 ),
 @chooser.choose_strategy(
   'sub.example-app.com',
   @strategy_class.canonical_domains_parsed,
   anchor_domains: @strategy_class.anchor_domains_parsed,
 )]
#=> [:canonical, :subdomain, :subdomain]

# -- The middleware, when Rack::DetectHost rejects the configured host --

## Host: localhost with no detected host classifies :canonical
@current = { site_host: 'localhost:3000' }
call_middleware({ 'HTTP_HOST' => 'localhost:3000', Rack::DetectHost.result_field_name => nil })
#=> ['canonical', 'localhost']

## Host: 127.0.0.1 is not configured here, so it stays :invalid
call_middleware({ 'HTTP_HOST' => '127.0.0.1:3000', Rack::DetectHost.result_field_name => nil })
#=> ['invalid', 'localhost:3000']

## A configured IP literal is read from the Host header the same way
@current = { site_host: '127.0.0.1:3000' }
call_middleware({ 'HTTP_HOST' => '127.0.0.1:3000', Rack::DetectHost.result_field_name => nil })
#=> ['canonical', '127.0.0.1']

## A doubled Host naming the configured host is not read (#4517)
@current = { site_host: 'localhost:3000' }
call_middleware({ 'HTTP_HOST' => 'localhost:3000, localhost:3000', Rack::DetectHost.result_field_name => nil })
#=> ['invalid', 'localhost:3000']

## A detected host always wins over the Host header
@current = { site_host: 'localhost:3000' }
call_middleware({ 'HTTP_HOST' => 'localhost:3000', Rack::DetectHost.result_field_name => 'other.example.com' })
#=> ['invalid', 'other.example.com']

# -- A forwarded host that Rack::DetectHost refused --
#
# A single X-Forwarded-Host from a trusted proxy with userinfo ('@') in it
# detects no host, and Rack::DetectHost does not continue with Host. The
# Host header is not read for that request here either.

## A refused X-Forwarded-Host is not replaced by a Host that names the configured host
@current = { site_host: '127.0.0.1:3000' }
call_stack({ 'HTTP_HOST' => '127.0.0.1:3000', 'HTTP_X_FORWARDED_HOST' => 'user@tenant.example.com' })
#=> ['invalid', '127.0.0.1:3000']

## The same for a configured localhost
@current = { site_host: 'localhost:3000' }
call_stack({ 'HTTP_HOST' => 'localhost:3000', 'HTTP_X_FORWARDED_HOST' => 'user:pw@localhost:3000' })
#=> ['invalid', 'localhost:3000']

## The same for a configured special-use name, which Rack::DetectHost detects from Host on other requests
@current = { site_host: 'onetime.test:3000' }
call_stack({ 'HTTP_HOST' => 'onetime.test:3000', 'HTTP_X_FORWARDED_HOST' => 'user@tenant.example.com' })
#=> ['invalid', 'onetime.test:3000']

## And for the other special-use suffixes that parse to a ConfiguredHost
%w[app.localhost acme.example printer.local ots.internal].map do |host|
  @current = { site_host: "#{host}:3000" }
  call_stack({ 'HTTP_HOST' => "#{host}:3000", 'HTTP_X_FORWARDED_HOST' => 'user@tenant.example.com' }).first
end.uniq
#=> ['invalid']

## Without X-Forwarded-Host a special-use name is detected and classified as before
%w[app.localhost onetime.test acme.example printer.local ots.internal].map do |host|
  @current = { site_host: "#{host}:3000" }
  call_stack({ 'HTTP_HOST' => "#{host}:3000" }).first
end.uniq
#=> ['canonical']

## The strategy reads the refusal from the env, whoever ran DetectHost
@current = { site_host: '127.0.0.1:3000' }
call_middleware({
  'HTTP_HOST' => '127.0.0.1:3000',
  Rack::DetectHost.result_field_name => nil,
  Rack::DetectHost.forwarded_host_refused_field_name => true,
})
#=> ['invalid', '127.0.0.1:3000']

## Without X-Forwarded-Host the configured host is still read from Host
@current = { site_host: '127.0.0.1:3000' }
call_stack({ 'HTTP_HOST' => '127.0.0.1:3000' })
#=> ['canonical', '127.0.0.1']

## An X-Forwarded-Host that repeats the configured IP literal still continues with Host
@current = { site_host: '127.0.0.1:3000' }
call_stack({ 'HTTP_HOST' => '127.0.0.1:3000', 'HTTP_X_FORWARDED_HOST' => '127.0.0.1:3000' })
#=> ['canonical', '127.0.0.1']

## An X-Forwarded-Host of localhost still continues with Host
@current = { site_host: 'localhost:3000' }
call_stack({ 'HTTP_HOST' => 'localhost:3000', 'HTTP_X_FORWARDED_HOST' => 'localhost' })
#=> ['canonical', 'localhost']

## A proxy that forwards the public host is classified by that host
@current = { site_host: 'secrets.example.com' }
call_stack({ 'HTTP_HOST' => '127.0.0.1:3000', 'HTTP_X_FORWARDED_HOST' => 'secrets.example.com' })
#=> ['canonical', 'secrets.example.com']

## A peer that is not a trusted proxy has its X-Forwarded-Host discarded, userinfo or not
@current = { site_host: '127.0.0.1:3000' }
call_stack({
  'HTTP_HOST' => '127.0.0.1:3000',
  'HTTP_X_FORWARDED_HOST' => 'user@tenant.example.com',
  'REMOTE_ADDR' => '203.0.113.9',
})
#=> ['canonical', '127.0.0.1']

## A multi-valued X-Forwarded-Host is skipped, not refused, and Host is still read
@current = { site_host: '127.0.0.1:3000' }
call_stack({
  'HTTP_HOST' => '127.0.0.1:3000',
  'HTTP_X_FORWARDED_HOST' => 'user@tenant.example.com, tenant.example.com',
})
#=> ['canonical', '127.0.0.1']

# Teardown
Onetime::Runtime.features = Onetime::Runtime.features.with(domains_enabled: false)
@strategy_class.reset!
@strategy_class.initialize_from_config
