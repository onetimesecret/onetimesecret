# try/unit/middleware/health_access_control_try.rb
#
# frozen_string_literal: true

# Tests for Onetime::Middleware::HealthAccessControl
#
# This middleware restricts health check endpoints to requests from localhost
# and private network IPs. Public IPs receive a 403 JSON error response.
#
# Matching is MOUNT-RELATIVE: the middleware runs inside Rack::URLMap, so it
# sees PATH_INFO with the mount prefix stripped. The paths it matches are
# therefore /health and /health/* — which covers the auth app's externally
# visible /auth/health, since that arrives as SCRIPT_NAME='/auth' +
# PATH_INFO='/health' (full auth mode; in other modes the auth app is
# unmounted and no app routes /auth/health at all).
#
# Matching is on the NORMALIZED path (Otto::Utils.normalize_path — unescape,
# strip one trailing slash), the same canonicalization the Otto router applies
# before dispatch. Gating the raw string would let `/health/` or
# `/health%2Fadvanced` through to the handler ungated.
#
# IP classification is delegated to Otto::Privacy::IPPrivacy.private_or_localhost?
#
# Test categories:
#   1. health_endpoint? - Path matching for health endpoints
#   2. Otto::Privacy::IPPrivacy.private_or_localhost? - IP classification
#   3. call - Request flow (allow/deny based on IP and path)

require_relative '../../support/test_helpers'

OT.boot! :test, false

require 'rack/mock'
require 'json'
require_relative '../../../lib/onetime/middleware/health_access_control'

# Test subclass to expose private methods
class TestHealthAccessControl < Onetime::Middleware::HealthAccessControl
  public :health_endpoint?
end

# Mock app that returns 200 OK
@mock_app = ->(env) { [200, { 'Content-Type' => 'text/plain' }, ['OK']] }
@middleware = TestHealthAccessControl.new(@mock_app)

# Helper to create mock request with specific IP and path
def create_env(path, ip)
  env = Rack::MockRequest.env_for("http://example.com#{path}")
  env['REMOTE_ADDR'] = ip
  env
end

# =================================================================
# health_endpoint? - Path matching
# =================================================================

## health_endpoint? - Matches exact /health path
@middleware.health_endpoint?('/health')
#=> true

## health_endpoint? - Matches /health/advanced subpath
@middleware.health_endpoint?('/health/advanced')
#=> true

## health_endpoint? - Matches /health/any/nested/path
@middleware.health_endpoint?('/health/foo/bar/baz')
#=> true

## health_endpoint? - Matches /health under ANY mount (auth app sees /health
## after URLMap strips the '/auth' prefix into SCRIPT_NAME)
@middleware.health_endpoint?('/health')
#=> true

## health_endpoint? - Does NOT match a mount-relative /auth/health
## No app ROUTES a PATH_INFO of '/auth/health': in full mode the auth app's
## health endpoint reaches this middleware as PATH_INFO='/health'; in other
## modes the auth app is unmounted and the request 404s at core's router, so
## a literal branch here would only gate a 404.
@middleware.health_endpoint?('/auth/health')
#=> false

## health_endpoint? - Matches /health/ (trailing slash — the router strips it
## before dispatch, so the gate must too)
@middleware.health_endpoint?('/health/')
#=> true

## health_endpoint? - Matches /health%2Fadvanced (percent-encoded — the router
## unescapes before dispatch, so the gate must too)
@middleware.health_endpoint?('/health%2Fadvanced')
#=> true

## health_endpoint? - Matches /%68ealth (percent-encoded first segment)
@middleware.health_endpoint?('/%68ealth')
#=> true

## health_endpoint? - Matches /x/../health/advanced (PathTraversal resolves
## the dot segment before the router sees it)
@middleware.health_endpoint?('/x/../health/advanced')
#=> true

## health_endpoint? - Matches /he%00alth (UTF8Sanitizer drops the NUL)
@middleware.health_endpoint?('/he%00alth')
#=> true

## health_endpoint? - A path PathForms cannot judge is restricted, not opened
@middleware.health_endpoint?("/#{'a' * 5000}")
#=> true

## health_endpoint? - Does not match /x/../healthy
@middleware.health_endpoint?('/x/../healthy')
#=> false

## health_endpoint? - Does NOT match root path
@middleware.health_endpoint?('/')
#=> false

## health_endpoint? - Does NOT match /api path
@middleware.health_endpoint?('/api')
#=> false

## health_endpoint? - Does NOT match /healthcheck (different path)
@middleware.health_endpoint?('/healthcheck')
#=> false

## health_endpoint? - Does NOT match /health-status (different path)
@middleware.health_endpoint?('/health-status')
#=> false

## health_endpoint? - Does NOT match path containing health elsewhere
@middleware.health_endpoint?('/api/health-check')
#=> false

## health_endpoint? - Does NOT match /healthy (prefix only)
@middleware.health_endpoint?('/healthy')
#=> false

# =================================================================
# Otto::Privacy::IPPrivacy.private_or_localhost? - IPv4 loopback
# =================================================================

## Otto IP check - IPv4 localhost 127.0.0.1
Otto::Privacy::IPPrivacy.private_or_localhost?('127.0.0.1')
#=> true

## Otto IP check - IPv4 localhost 127.0.0.2
Otto::Privacy::IPPrivacy.private_or_localhost?('127.0.0.2')
#=> true

## Otto IP check - IPv6 localhost ::1
Otto::Privacy::IPPrivacy.private_or_localhost?('::1')
#=> true

# =================================================================
# Otto::Privacy::IPPrivacy.private_or_localhost? - RFC 1918 private ranges
# =================================================================

## Otto IP check - 10.0.0.1 is private
Otto::Privacy::IPPrivacy.private_or_localhost?('10.0.0.1')
#=> true

## Otto IP check - 10.255.255.255 is private
Otto::Privacy::IPPrivacy.private_or_localhost?('10.255.255.255')
#=> true

## Otto IP check - 172.16.0.1 is private
Otto::Privacy::IPPrivacy.private_or_localhost?('172.16.0.1')
#=> true

## Otto IP check - 172.31.255.255 is private
Otto::Privacy::IPPrivacy.private_or_localhost?('172.31.255.255')
#=> true

## Otto IP check - 192.168.0.1 is private
Otto::Privacy::IPPrivacy.private_or_localhost?('192.168.0.1')
#=> true

## Otto IP check - 192.168.255.255 is private
Otto::Privacy::IPPrivacy.private_or_localhost?('192.168.255.255')
#=> true

# =================================================================
# Otto::Privacy::IPPrivacy.private_or_localhost? - Public IPs (false)
# =================================================================

## Otto IP check - Google DNS 8.8.8.8 is public
Otto::Privacy::IPPrivacy.private_or_localhost?('8.8.8.8')
#=> false

## Otto IP check - Cloudflare DNS 1.1.1.1 is public
Otto::Privacy::IPPrivacy.private_or_localhost?('1.1.1.1')
#=> false

## Otto IP check - Random public IP 203.0.113.50
Otto::Privacy::IPPrivacy.private_or_localhost?('203.0.113.50')
#=> false

## Otto IP check - IPv6 public 2001:db8::1
Otto::Privacy::IPPrivacy.private_or_localhost?('2001:db8::1')
#=> false

# =================================================================
# Otto::Privacy::IPPrivacy.private_or_localhost? - Edge cases
# =================================================================

## Otto IP check - Nil IP returns false (fail closed)
Otto::Privacy::IPPrivacy.private_or_localhost?(nil)
#=> false

## Otto IP check - Empty string returns false (fail closed)
Otto::Privacy::IPPrivacy.private_or_localhost?('')
#=> false

## Otto IP check - Invalid IP string returns false
Otto::Privacy::IPPrivacy.private_or_localhost?('not_an_ip')
#=> false

# =================================================================
# call - Allow health requests from private IPs
# =================================================================

## call - Allows /health from localhost 127.0.0.1
@env = create_env('/health', '127.0.0.1')
@status, @headers, @body = @middleware.call(@env)
@status
#=> 200

## call - Allows /health from ::1 (IPv6 localhost)
@env = create_env('/health', '::1')
@status, @headers, @body = @middleware.call(@env)
@status
#=> 200

## call - Allows /health/advanced from private IP 10.0.0.5
@env = create_env('/health/advanced', '10.0.0.5')
@status, @headers, @body = @middleware.call(@env)
@status
#=> 200

## call - Allows the auth app's health endpoint from 192.168.1.1
## Externally /auth/health; mount-relative PATH_INFO is '/health'.
@env = create_env('/health', '192.168.1.1')
@env['SCRIPT_NAME'] = '/auth'
@status, @headers, @body = @middleware.call(@env)
@status
#=> 200

## call - Allows /health from 172.16.0.1
@env = create_env('/health', '172.16.0.1')
@status, @headers, @body = @middleware.call(@env)
@status
#=> 200

# =================================================================
# call - Block health requests from public IPs with 403
# =================================================================

## call - Blocks /health from public IP 8.8.8.8
@env = create_env('/health', '8.8.8.8')
@status, @headers, @body = @middleware.call(@env)
@status
#=> 403

## call - Returns JSON error body for blocked request
@env = create_env('/health', '8.8.8.8')
@status, @headers, @body = @middleware.call(@env)
@response_body = JSON.parse(@body.first)
@response_body['error']
#=> 'Health endpoints restricted to private networks'

## call - Returns JSON content type for blocked request
@env = create_env('/health', '8.8.8.8')
@status, @headers, @body = @middleware.call(@env)
@headers['Content-Type']
#=> 'application/json'

## call - Blocks /health/advanced from public IP 1.1.1.1
@env = create_env('/health/advanced', '1.1.1.1')
@status, @headers, @body = @middleware.call(@env)
@status
#=> 403

## call - Blocks the percent-encoded alias /health%2Fadvanced from a public IP
## (the router would dispatch it as /health/advanced, so the gate must catch it)
@env = create_env('/health%2Fadvanced', '8.8.8.8')
@status, @headers, @body = @middleware.call(@env)
@status
#=> 403

## call - Blocks the dot-segment alias /x/../health/advanced from a public IP
@env = create_env('/', '8.8.8.8')
@env['PATH_INFO'] = '/x/../health/advanced'
@status, @headers, @body = @middleware.call(@env)
@status
#=> 403

## call - Blocks /health/ (trailing slash) from a public IP
@env = create_env('/health/', '8.8.8.8')
@status, @headers, @body = @middleware.call(@env)
@status
#=> 403

## call - Blocks the auth app's health endpoint from public IP 203.0.113.50
## Externally /auth/health; mount-relative PATH_INFO is '/health'.
@env = create_env('/health', '203.0.113.50')
@env['SCRIPT_NAME'] = '/auth'
@status, @headers, @body = @middleware.call(@env)
@status
#=> 403

## call - Blocks /health from IPv6 public address
@env = create_env('/health', '2001:db8::1')
@status, @headers, @body = @middleware.call(@env)
@status
#=> 403


# =================================================================
# call - Pass non-health requests through regardless of IP
# =================================================================

## call - Passes / through from public IP
@env = create_env('/', '8.8.8.8')
@status, @headers, @body = @middleware.call(@env)
@status
#=> 200

## call - Passes /api/secrets through from public IP
@env = create_env('/api/secrets', '203.0.113.50')
@status, @headers, @body = @middleware.call(@env)
@status
#=> 200

## call - Passes /healthcheck through from public IP (not a health endpoint)
@env = create_env('/healthcheck', '1.1.1.1')
@status, @headers, @body = @middleware.call(@env)
@status
#=> 200

## call - Passes /dashboard through from public IP
@env = create_env('/dashboard', '45.67.89.123')
@status, @headers, @body = @middleware.call(@env)
@status
#=> 200

## call - Passes /api/health-check through from public IP
@env = create_env('/api/health-check', '8.8.8.8')
@status, @headers, @body = @middleware.call(@env)
@status
#=> 200

# =================================================================
# call - X-Forwarded-For header spoofing protection
# =================================================================
#
# Rack::Request.ip has built-in protection against X-Forwarded-For spoofing:
# - If REMOTE_ADDR is a public IP (direct connection), it returns REMOTE_ADDR
#   and ignores X-Forwarded-For entirely
# - Only consults X-Forwarded-For when REMOTE_ADDR is a private/localhost IP
#   (indicating the request came through a trusted proxy)
#
# These tests document the expected security behavior.

## call - Blocks when public REMOTE_ADDR spoofs X-Forwarded-For as localhost
# An attacker with direct access cannot bypass by adding X-Forwarded-For header
@env = create_env('/health', '8.8.8.8')
@env['HTTP_X_FORWARDED_FOR'] = '127.0.0.1'
@status, @headers, @body = @middleware.call(@env)
@status
#=> 403

## call - Blocks when public REMOTE_ADDR spoofs X-Forwarded-For as private IP
@env = create_env('/health', '203.0.113.50')
@env['HTTP_X_FORWARDED_FOR'] = '10.0.0.1'
@status, @headers, @body = @middleware.call(@env)
@status
#=> 403

## call - Blocks when public REMOTE_ADDR has multiple spoofed X-Forwarded-For entries
@env = create_env('/health', '1.1.1.1')
@env['HTTP_X_FORWARDED_FOR'] = '127.0.0.1, 10.0.0.1, 192.168.1.1'
@status, @headers, @body = @middleware.call(@env)
@status
#=> 403

## call - Blocks public client via proxy with private REMOTE_ADDR
# When behind a load balancer (private REMOTE_ADDR), Rack trusts X-Forwarded-For
# and returns the real client IP. This correctly blocks public clients.
@env = create_env('/health', '127.0.0.1')
@env['HTTP_X_FORWARDED_FOR'] = '8.8.8.8'
@status, @headers, @body = @middleware.call(@env)
@status
#=> 403

## call - Blocks public client via load balancer
# Load balancer (10.0.0.1) forwards request from public client (203.0.113.50)
# Rack correctly extracts the public client IP from X-Forwarded-For
@env = create_env('/health', '10.0.0.1')
@env['HTTP_X_FORWARDED_FOR'] = '203.0.113.50'
@status, @headers, @body = @middleware.call(@env)
@status
#=> 403

## call - Allows internal client via a proxy otto vouched for
# Internal monitoring system (10.0.0.5) through a load balancer (10.0.0.1)
# that passed configured proxy trust: the resolved client is the real one.
@env = create_env('/health', '10.0.0.1')
@env['HTTP_X_FORWARDED_FOR'] = '10.0.0.5'
@env['otto.client_ip'] = '10.0.0.5'
@env[Otto::EnvKeys::VIA_TRUSTED_PROXY] = true
@status, @headers, @body = @middleware.call(@env)
@status
#=> 200

## call - Allows localhost client via a localhost proxy otto vouched for
@env = create_env('/health', '127.0.0.1')
@env['HTTP_X_FORWARDED_FOR'] = '127.0.0.2'
@env['otto.client_ip'] = '127.0.0.2'
@env[Otto::EnvKeys::VIA_TRUSTED_PROXY] = true
@status, @headers, @body = @middleware.call(@env)
@status
#=> 200

## call - Blocks any forwarded request behind a private proxy when proxy trust is off
# OTS-AUTHZ-health-gate-proxy-allow-all: with trusted_proxy disabled the
# resolved client is REMOTE_ADDR, the proxy's own private address, for every
# request it forwards. The forwarding header shows the real client is someone
# else, so the request is refused whatever that header claims.
@env = create_env('/health', '10.0.0.1')
@env['HTTP_X_FORWARDED_FOR'] = '10.0.0.5'
@env['otto.client_ip'] = '10.0.0.1'
@status, @headers, @body = @middleware.call(@env)
@status
#=> 403

## call - Blocks an RFC 7239 Forwarded request behind a loopback proxy when proxy trust is off
@env = create_env('/health', '127.0.0.1')
@env['HTTP_FORWARDED'] = 'for=203.0.113.9;proto=https'
@env['otto.client_ip'] = '127.0.0.1'
@status, @headers, @body = @middleware.call(@env)
@status
#=> 403

## call - Blocks a forwarded request from a peer that failed configured proxy trust
@env = create_env('/health', '10.0.0.9')
@env['HTTP_X_REAL_IP'] = '10.0.0.5'
@env['otto.client_ip'] = '10.0.0.9'
@env[Otto::EnvKeys::VIA_TRUSTED_PROXY] = false
@status, @headers, @body = @middleware.call(@env)
@status
#=> 403

## call - Allows a direct private health checker that sends no forwarding header
@env = create_env('/health', '10.0.0.1')
@env['otto.client_ip'] = '10.0.0.1'
@status, @headers, @body = @middleware.call(@env)
@status
#=> 200

# =================================================================
# HEALTH_TRUSTED_CIDR env var - custom ranges
# =================================================================
# The default middleware above uses the default (100.64.0.0/10).
# These tests create fresh instances with explicit env overrides.

## HEALTH_TRUSTED_CIDR - custom single CIDR allows matching IP
ENV['HEALTH_TRUSTED_CIDR'] = '203.0.113.0/24'
@custom_middleware = TestHealthAccessControl.new(@mock_app)
@env = create_env('/health', '203.0.113.50')
@status, _, _ = @custom_middleware.call(@env)
@status
#=> 200

## HEALTH_TRUSTED_CIDR - custom CIDR does not allow IP outside range
@env = create_env('/health', '203.0.114.1')
@status, _, _ = @custom_middleware.call(@env)
@status
#=> 403

## HEALTH_TRUSTED_CIDR - multiple CIDRs comma-separated
ENV['HEALTH_TRUSTED_CIDR'] = '203.0.113.0/24,198.51.100.0/24'
@custom_middleware = TestHealthAccessControl.new(@mock_app)
@env = create_env('/health', '198.51.100.5')
@status, _, _ = @custom_middleware.call(@env)
@status
#=> 200

## HEALTH_TRUSTED_CIDR - empty value disables extra ranges
ENV['HEALTH_TRUSTED_CIDR'] = ''
@custom_middleware = TestHealthAccessControl.new(@mock_app)
@env = create_env('/health', '100.64.218.0')
@status, _, _ = @custom_middleware.call(@env)
@status
#=> 403

## HEALTH_TRUSTED_CIDR - unset restores default (RFC 1918 only)
ENV.delete('HEALTH_TRUSTED_CIDR')

## No client IP (otto 2.13 marker pair, REMOTE_ADDR left raw as the private proxy) is denied
@env = create_env('/health', '10.0.0.5')
@env['otto.ip_match'] = ->(*) { false }
@env['otto.peer_relayed'] = true
@status, _, _ = @middleware.call(@env)
@status
#=> 403

## The canonical otto.client_ip decides, not REMOTE_ADDR
@env = create_env('/health', '10.0.0.5')
@env['otto.client_ip'] = '203.0.113.0'
@status, _, _ = @middleware.call(@env)
@status
#=> 403
