# lib/onetime/security/certificate_prompt_guard.rb
#
# frozen_string_literal: true

require 'openssl'

module Onetime
  module Security
    # Makes OpenSSL refuse a certificate that would need a pass phrase.
    #
    # A PEM block can have the RFC 1421 headers that mark it as encrypted
    # ("Proc-Type: 4,ENCRYPTED"). For a certificate the openssl gem passes no
    # password callback to PEM_read_bio_X509, so OpenSSL's default one runs: it
    # writes "Enter PEM pass phrase:" to the terminal, or to stdin and stderr
    # without one, and waits for a person to type. A server thread that parses
    # such a value never comes back when the process has a terminal or an open
    # stdin.
    #
    # Nobody encrypts a certificate: it is public. So the value is refused with
    # the error that any unreadable certificate gets, and the callers that
    # handle that error need no change.
    #
    # Prepended to the class instead of called at each parse, because most
    # certificates from outside are parsed inside gems: ruby-saml and
    # omniauth-saml (the certificate inside a SAML response, before its
    # signature is checked, and the ones in IdP metadata), webauthn,
    # tpm-key_attestation and safety_net_attestation (the attestation of a new
    # passkey). DER is tried before PEM in each of them, so a value that is
    # expected to be DER gets to the PEM reader as well.
    #
    # The test is for the header name anywhere in the value. OpenSSL compares
    # it case-sensitively at the start of the header (PEM_get_EVP_CIPHER_INFO),
    # so without these bytes it never asks. RE-VERIFY on an openssl gem bump:
    # certificate_prompt_guard_spec.rb parses in a child process with a
    # terminal and fails if OpenSSL asks.
    #
    # Private keys are not covered. OpenSSL::PKey asks in the same way, but
    # reads only operator configuration and DER that a gem built itself.
    module CertificatePromptGuard
      ENCRYPTION_HEADER = 'Proc-Type:'.b.freeze

      # @param value [Object] what a caller passes to OpenSSL
      # @raise [OpenSSL::X509::CertificateError]
      def self.check!(value)
        # Same order as the gem: an object that converts to DER is never PEM.
        return if value.respond_to?(:to_der)

        text = String.try_convert(value)
        return unless text&.b&.include?(ENCRYPTION_HEADER)

        raise OpenSSL::X509::CertificateError, 'encrypted PEM is not accepted for a certificate'
      end

      # OpenSSL::X509::Certificate.new
      module Initialize
        def initialize(*args)
          CertificatePromptGuard.check!(args.first) unless args.empty?
          super
        end
      end

      # OpenSSL::X509::Certificate.load (and .load_file, which calls it)
      module Load
        def load(value)
          CertificatePromptGuard.check!(value)
          super
        end
      end

      OpenSSL::X509::Certificate.prepend(Initialize)
      OpenSSL::X509::Certificate.singleton_class.prepend(Load)
    end
  end
end
