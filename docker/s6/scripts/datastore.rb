# frozen_string_literal: true

# Use the same defaults, ERB and operator overrides as boot, without connecting
# to a datastore. Only the mode goes back to the supervisor.
require 'onetime'

OT::Config.before_load
config = OT::Config.load
uri    = config.dig('redis', 'uri').to_s.strip.gsub(/\A["']|["']\z/, '')
secret = config.dig('site', 'secret').to_s.strip

if uri.empty?
  abort
elsif uri == 'redis://localhost:6379/0'
  puts 'bundled'
elsif secret.empty? || secret == 'CHANGEME'
  puts 'missing-secret'
else
  puts 'external'
end
