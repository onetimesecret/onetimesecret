# lib/onetime/key_derivation.rb
#
# frozen_string_literal: true

require 'openssl'
require 'base64'

module Onetime
  # Centralized HKDF-based key derivation (RFC 5869).
  #
  # All purpose-specific keys are derived from a single root SECRET
  # using OpenSSL::KDF.hkdf with explicit context strings. Cryptographic
  # separation is guaranteed by distinct `info` values.
  #
  # The versioned salt allows changing the derivation scheme in future
  # major versions without breaking existing installations (bump the
  # salt, keep the old one for migration).
  #
  #   SECRET (64 random bytes, operator-provided or generated)
  #       ├── session        ← HKDF(SECRET, info="session",       len=64)  → SESSION_SECRET
  #       ├── verifiable-id  ← HKDF(SECRET, info="verifiable-id", len=32)  → IDENTIFIER_SECRET
  #       ├── familia-enc    ← HKDF(SECRET, info="familia-enc",   len=32)  [runtime only]
  #       ├── key-verifier   ← HKDF(SECRET, info="key-verifier",  len=32)  [runtime only]
  #       ├── paseto-signing ← HKDF(SECRET, info="paseto-v4-public-signing", len=32) [runtime only]
  #       └── oauth-paseto   ← HKDF(SECRET, info="oauth-paseto-v4-public-signing", len=32) [runtime only]
  #
  module KeyDerivation
    SALT = 'onetimesecret-v1'

    # Single source of truth for HKDF-derived keys (ADR-008 Category 1).
    #
    # Only secrets that are deterministically derived from SECRET belong here.
    # Independent secrets (AUTH_SECRET, ARGON2_SECRET) and federation-shared
    # secrets are managed separately.
    #
    # Entries with :env_var are written to .env by init.rake.
    # Entries without :env_var (familia_enc) are derived at runtime only.
    PURPOSES = {
      session: { info: 'session', length: 64, env_var: 'SESSION_SECRET' },
      identifier: { info: 'verifiable-id', length: 32, env_var: 'IDENTIFIER_SECRET' },
      familia_enc: { info: 'familia-enc', length: 32 },
      # Boot-time key verifier (C10/QS-6): stored in the datastore so a boot
      # can detect that the running SECRET is not the one the data was
      # encrypted with. One-way and purpose-separated: publishing it reveals
      # nothing about SECRET or any working key beyond an offline-guessing
      # oracle, which is irrelevant for the 64-random-byte SECRETs that
      # `rake ots:secrets` generates.
      key_verifier: { info: 'key-verifier', length: 32 },
      # Ed25519 seed for the v3 API bearer tokens (PASETO v4.public, #2427).
      # Runtime only: the key pair and its `kid` are derived from the seed at
      # boot (Onetime::Paseto::Keyring), nothing is written to .env or the
      # datastore. Only the current SECRET signs and verifies bearer tokens.
      paseto_signing: { info: 'paseto-v4-public-signing', length: 32 },
      # OAuth access tokens use a distinct Ed25519 key from API v3.
      oauth_paseto_signing: { info: 'oauth-paseto-v4-public-signing', length: 32 },
    }.freeze

    # Derive raw bytes for a given purpose.
    #
    # @param secret [String] root secret (any length, but 64+ bytes recommended)
    # @param purpose [Symbol] one of PURPOSES keys
    # @param salt [String] override salt (default: SALT)
    # @return [String] raw derived key bytes
    def self.derive(secret, purpose, salt: SALT)
      config = PURPOSES.fetch(purpose) do
        raise ArgumentError, "unknown purpose: #{purpose.inspect}"
      end

      OpenSSL::KDF.hkdf(
        secret.to_s,
        salt: salt,
        info: config[:info],
        length: config[:length],
        hash: 'SHA256',
      )
    end

    # Derive and return as hex string.
    def self.derive_hex(secret, purpose, salt: SALT)
      derive(secret, purpose, salt: salt).unpack1('H*')
    end

    # Derive and return as strict Base64 (no newlines).
    def self.derive_base64(secret, purpose, salt: SALT)
      Base64.strict_encode64(derive(secret, purpose, salt: salt))
    end

    # Convenience: derive a session-internal subkey via HKDF.
    # Used by Onetime::Session::RackStore to get hmac / encryption keys from
    # the session secret.
    #
    # @param session_secret [String] the session master secret
    # @param sub_purpose [String] e.g. "hmac", "encryption"
    # @return [String] hex-encoded 32-byte key
    def self.derive_session_subkey(session_secret, sub_purpose)
      raw = OpenSSL::KDF.hkdf(
        session_secret.to_s,
        salt: SALT,
        info: "session-#{sub_purpose}",
        length: 32,
        hash: 'SHA256',
      )
      raw.unpack1('H*')
    end
  end
end
