# lib/onetime/session/csrf_token.rb
#
# frozen_string_literal: true

require_relative '../session'

module Onetime
  # The CSRF secrets a session carries, and the rule that they belong to one
  # session id. Whoever could read a session under its old id has seen a token
  # made from these secrets, so a session that moves to a new id starts new
  # ones. Every path that renews the id and keeps the session data calls
  # {drop!}: Onetime::Session::Rotation, Onetime::Logic::Base#rotate_session!
  # and the full-mode hooks of a password change and a passkey removal. A path
  # that clears the session needs nothing.
  #
  # Nothing has to be created here. Rack::Protection makes a new secret when
  # the session has none, and Onetime::Middleware::CsrfResponseHeader sends a
  # token made from it on the same response as the new cookie.
  module Session::CsrfToken
    # Rack::Protection::AuthenticityToken's default key (the `shrimp` and
    # X-CSRF-Token check), and Roda route_csrf's default key (Rodauth forms,
    # such as the OAuth consent page). Both are the string form the session
    # stores.
    KEYS = %w[csrf _roda_csrf_secret].freeze

    extend self

    # @param session [#delete] the request's session
    # @return [void]
    def drop!(session)
      KEYS.each { |key| session.delete(key) }
      nil
    end
  end
end
