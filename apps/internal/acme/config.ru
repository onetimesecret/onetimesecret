# apps/internal/acme/config.ru
#
# frozen_string_literal: true

#
# Standalone rackup for the Internal ACME application.
#
# Use this when the ACME endpoint is NOT auto-mounted inside the main
# application process (i.e. features.domains.acme.enabled is false in
# the main config). Caddy's on-demand TLS `permission http` endpoint
# should point at whatever address and port this process binds to.
#
# The application is mapped at its own prefix, /api/internal/acme, as in
# the main process, so the URLs are the same in both modes
# (/api/internal/acme/ask and /api/internal/acme/events). It is not only
# cosmetic: the universal middleware's CSRF check exempts /api/ requests
# without a session, and at the root POST /events was refused with 403.
#
# Usage (always pass the bind address):
#
#   $ rackup apps/internal/acme/config.ru -o 127.0.0.1 -p 12020
#
# rackup chooses the bind address before it evaluates this file, so
# nothing here can change it. Without -o/-p it binds 0.0.0.0:9292
# outside development. LocalhostOnly still refuses non-loopback peers,
# but the endpoint should not listen on a public interface at all.
#

ENV['RACK_ENV']     ||= 'production'
ENV['ONETIME_HOME'] ||= File.expand_path('../../..', __dir__).freeze

onetime_home = ENV.fetch('ONETIME_HOME')
lib_path     = File.join(onetime_home, 'lib')
$LOAD_PATH.unshift(lib_path) unless $LOAD_PATH.include?(lib_path)

require 'onetime'

Onetime.boot! :app

# Load the ACME application directly (bypasses the registry which may
# skip it when features.domains.acme.enabled is false).
require File.join(onetime_home, 'apps', 'internal', 'acme', 'application')

# The configured address is what Caddy is expected to call. rackup has
# already bound by the time this runs, so log the flags that match it.
host = OT.conf.get('features.domains.acme.listen_address', '127.0.0.1')
port = OT.conf.get('features.domains.acme.port', '12020').to_s

Onetime.app_logger.info "Starting standalone ACME endpoint; expected bind #{host}:#{port} " \
                        "(rackup apps/internal/acme/config.ru -o #{host} -p #{port})"

map Internal::ACME::Application.uri_prefix do
  run Internal::ACME::Application.new
end
