# apps/web/auth/spec/integration/oauth/oauth_helper.rb
#
# frozen_string_literal: true

require 'openssl'
require 'securerandom'

# Auth::Config boots once when the first spec loads spec_helper. Every
# entry point needs the same client list, including isolated file runs.
ENV['AUTH_OAUTH_ENABLED']           = 'true'
ENV['OAUTH_ISSUER']               ||= 'http://localhost:3000/auth'
ENV['OAUTH_JWT_RSA_PRIVATE_KEY']  ||= OpenSSL::PKey::RSA.new(2048).to_pem
ENV['OAUTH_SP_DEV_CLIENT_SECRET'] ||= "spec-sp-secret-#{SecureRandom.hex(12)}"
ENV['OAUTH_PASETO_CLIENT_IDS']      = 'another-client ots-paseto-spec'
ENV['AUTHENTICATION_MODE']        ||= 'full'
ENV['RACK_ENV']                   ||= 'test'

require_relative '../../spec_helper'
