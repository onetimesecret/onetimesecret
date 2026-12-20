# lib/onetime/initializers/setup_paseto_keys.rb
#
# frozen_string_literal: true

require_relative '../paseto'

module Onetime
  module Initializers
    # SetupPasetoKeys initializer
    #
    # Derives the Ed25519 keyring the v3 API bearer tokens (PASETO
    # v4.public, #2427) are signed and verified with. Pure derivation from
    # the current root SECRET (Onetime::Paseto::Keyring.derive),
    # so it needs no datastore and runs in database-less boots too.
    #
    # It runs whether or not auth.paseto.enabled is set: the derivation is
    # cheap, the result is read only when a token is issued or presented, and
    # keeping it unconditional lets the operator flag change at runtime (and
    # lets tests flip it per example) without a second boot.
    #
    # Without a secret there is nothing to derive from, and the boot goes on
    # without a keyring rather than stopping here: Onetime::Config.after_load
    # admits an empty site.secret under development.allow_nil_global_secret
    # (with its warning), and bearer tokens are an optional feature that must
    # not take that boot down. The gap is closed at request time, not open:
    # Onetime::Paseto.keyring raises KeyringUnavailable, which
    # PasetoAuthStrategy answers with a terminal refusal of every presented
    # token and POST /api/v3/token with a 500, never a token.
    #
    # Strength floor against offline guessing of SECRET. Every
    # issued token is signed with a key derived from SECRET alone and names
    # its kid, so a token is an offline oracle for guessing SECRET. Boot
    # accepts any non-empty SECRET other than CHANGEME, so a short or
    # guessable one would make every token a way to recover it, and with it
    # every key HKDF derives from it. A SECRET shorter than
    # MIN_SECRET_LENGTH therefore gets no keyring, exactly like an empty one:
    # tokens are refused, the rest of the app boots, and the log names the
    # fix. 32 characters is 128 bits as hex, the floor for an HKDF input
    # keying material that must withstand offline guessing.
    #
    # Runtime state set:
    # - Onetime::Runtime.security.paseto_keyring (nil when no secret is set)
    #
    class SetupPasetoKeys < Onetime::Boot::Initializer
      @depends_on = [:logging, :secrets]
      @provides   = [:paseto_keys]

      MIN_SECRET_LENGTH = Onetime::Paseto::MIN_SECRET_LENGTH

      def execute(_context)
        secret = OT.conf.get('site.secret')
        if secret.to_s.empty?
          Onetime::Runtime.update_security(paseto_keyring: nil)
          OT.boot_logger.warn 'PASETO keyring not derived: site.secret is empty; ' \
                              'bearer tokens cannot be issued or verified until SECRET is set'
          return
        end

        if secret.to_s.length < MIN_SECRET_LENGTH
          Onetime::Runtime.update_security(paseto_keyring: nil)
          OT.boot_logger.error "PASETO keyring not derived: site.secret is shorter than #{MIN_SECRET_LENGTH} " \
                               'characters, and every bearer token would be an offline oracle for it. ' \
                               'Bearer tokens are refused until SECRET is rotated to a strong value ' \
                               '(openssl rand -hex 32; see docs/runbooks/secret-rotation.md)'
          return
        end

        keyring = Onetime::Paseto::Keyring.derive(secret)
        Onetime::Runtime.update_security(paseto_keyring: keyring)

        OT.boot_logger.debug 'Derived PASETO signing keyring',
          signing_kid: keyring.signing_key.kid,
          accepted_kids: keyring.kids
      end
    end
  end
end
