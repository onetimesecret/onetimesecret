# lib/onetime/models/sso_link_session_binding.rb
#
# frozen_string_literal: true

require 'digest'

require 'rack/utils'

module Onetime
  # Ties an SSO linking token to the browser session that made the SSO sign-in.
  # Shared by SsoLinkChallenge (finished with the account's password) and
  # SsoLinkVerification (finished with a link mailed to the account's address).
  #
  # The password or the mailbox proves who owns the ACCOUNT. It says nothing
  # about who owns the IdP identity that the token would bind: that is whoever
  # made the SSO round-trip. The two are the same person only when the token is
  # used in the browser that made the round-trip. So the record has a digest of
  # that browser session's id (#session_digest) and answers to no other session
  # (#issued_to?).
  module SsoLinkSessionBinding
    def self.included(base)
      base.extend(ClassMethods)
      # SHA-256 of the id of the session that made the SSO round-trip. A digest,
      # so that this record is not a second place a session id can be read from.
      base.field :session_digest
    end

    module ClassMethods
      # @param sid [String, #public_id, nil] a session id
      # @return [String] hex SHA-256 of the plain id
      def digest_session(sid)
        Digest::SHA256.hexdigest(plain_session_id(sid))
      end

      # The digest to store in a new record. A record that names no session
      # answers to none (#issued_to?), so one is not minted.
      #
      # @param sid [String, #public_id] id of the session that made the sign-in
      # @return [String] hex SHA-256 of the plain id
      # @raise [ArgumentError] when sid is empty
      def digest_for_issue(sid)
        if plain_session_id(sid).empty?
          raise ArgumentError, "#{name} needs the session that made the sign-in"
        end

        digest_session(sid)
      end

      # The plain id, from a string or from the session's own id object
      # (Rack::Session::SessionId), as Onetime::Session::Ended takes it.
      #
      # @param sid [String, #public_id, nil]
      # @return [String] '' when there is none
      def plain_session_id(sid)
        (sid.respond_to?(:public_id) ? sid.public_id : sid).to_s
      end
    end

    # Whether this token was minted for the session `sid` names. False for an
    # empty sid, and for a record that names no session: one written before the
    # binding existed is refused, and the person signs in with SSO again.
    #
    # @param sid [String, #public_id, nil] the current request's session id
    # @return [Boolean]
    def issued_to?(sid)
      expected = session_digest.to_s
      return false if expected.empty? || self.class.plain_session_id(sid).empty?

      Rack::Utils.secure_compare(expected, self.class.digest_session(sid))
    end
  end
end
