# lib/onetime/models/features/passphrase_hashing.rb
#
# frozen_string_literal: true

require 'argon2'
require 'bcrypt'

module Onetime
  module Models
    module Features
      module PassphraseHashing
        Familia::Base.add_feature self, :passphrase_hashing

        def self.included(base)
          OT.ld "[features] #{base}: #{name}"
          base.include InstanceMethods
          base.field :passphrase
          base.field :passphrase_encryption
          base.attr_reader :passphrase_temp
        end

        # Replaces the hash while the stored one is still the one that was read.
        UPGRADE_PASSPHRASE_HASH = <<~LUA
          if redis.call('HGET', KEYS[1], 'passphrase') ~= ARGV[1] then return 0 end
          redis.call('HSET', KEYS[1], 'passphrase', ARGV[2], 'passphrase_encryption', ARGV[3])
          return 1
        LUA

        module InstanceMethods
          def update_passphrase!(val, **)
            update_passphrase(val)
              .save_fields(:passphrase_encryption, :passphrase)
          end

          # Store the same passphrase under the current hash algorithm.
          #
          # For a passphrase that this instance just verified. Hashing takes
          # time, and the owner can set a new passphrase meanwhile, so the hash
          # is replaced only while the stored one is still the one this
          # instance loaded. #update_passphrase! would put the old passphrase
          # back.
          #
          # @param val [String] the verified plaintext passphrase
          # @return [Boolean] false when the stored hash is another one, and
          #   nothing was written
          def upgrade_passphrase_hash!(val)
            stored = dbclient.hget(dbkey, 'passphrase').to_s
            return false if stored.empty?
            return false unless deserialize_value(stored, field_name: :passphrase) == passphrase

            upgraded = hash_passphrase(val)
            written  = dbclient.eval(
              UPGRADE_PASSPHRASE_HASH,
              keys: [dbkey],
              argv: [stored, serialize_value(upgraded), serialize_value('2')],
            ).to_i == 1
            return false unless written

            self.passphrase            = upgraded
            self.passphrase_encryption = '2'
            clear_dirty!(:passphrase, :passphrase_encryption)
            true
          end

          # Hash a new passphrase using argon2id.
          #
          # @param val [String] The plaintext passphrase to hash
          # @return [self] Enable method chaining
          def update_passphrase(val, **)
            self.passphrase_encryption = '2'
            self.passphrase            = hash_passphrase(val)
            self
          end

          # Compute an Argon2id hash without modifying the record.
          def hash_passphrase(val)
            ::Argon2::Password.create(val, argon2_hash_cost)
          end

          def has_passphrase?
            !passphrase.to_s.empty?
          end

          # Verify a passphrase against the stored hash.
          # Supports argon2id (passphrase_encryption='2') and
          # bcrypt (passphrase_encryption='1' or legacy) hashes.
          #
          # @param val [String] The plaintext passphrase to verify
          # @return [Boolean] true if the passphrase matches
          def passphrase?(val)
            return false if passphrase.to_s.empty?

            if argon2_hash?(passphrase)
              ::Argon2::Password.verify_password(val, passphrase)
            else
              BCrypt::Password.new(passphrase) == val
            end
          rescue BCrypt::Errors::InvalidHash => ex
            OT.li "[passphrase?] Invalid BCrypt hash: #{ex.message}"
            false
          rescue ::Argon2::ArgonHashFail => ex
            OT.li "[passphrase?] Argon2 hash operation failed: #{ex.message}"
            false
          end

          def argon2_hash?(hash)
            hash.to_s.start_with?('$argon2id$')
          end

          def argon2_hash_cost
            if ENV['RACK_ENV'] == 'test'
              { t_cost: 1, m_cost: 5, p_cost: 1 }
            else
              { t_cost: 2, m_cost: 16, p_cost: 1 }
            end
          end
        end
      end
    end
  end
end
