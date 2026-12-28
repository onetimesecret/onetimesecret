# lib/onetime/security/pem_prompt_guard.rb
#
# frozen_string_literal: true

require 'openssl'

module Onetime
  module Security
    # Keeps OpenSSL from asking for a pass phrase when it reads a certificate
    # or a key.
    #
    # A PEM block can be encrypted. Without a password OpenSSL writes "Enter
    # PEM pass phrase:" to the terminal, or uses stdin and stderr when there is
    # none, and waits for a person to type. The Ruby thread that reads the
    # value keeps the global lock while it waits, so the whole server process
    # stops when it has a terminal or an open stdin.
    #
    # Prepended to the OpenSSL classes instead of called where values are read,
    # because most values from outside are read inside gems (SAML responses and
    # metadata, passkey attestations and public keys). The gems expect DER, but
    # the openssl gem tries PEM on whatever is not valid DER.
    #
    # Not covered, because nothing here gives them a value from outside: CRLs,
    # certificate requests, PKCS7, SSL sessions, EC parameters, and a File
    # passed in place of a string.
    #
    # A refused value gets the error of any unreadable certificate or key.
    # RE-VERIFY on an openssl gem bump: pem_prompt_guard_spec.rb reads values in
    # a child process with a terminal and fails if OpenSSL asks.
    module PemPromptGuard
      PEM_BEGIN         = '-----BEGIN '.b.freeze
      ENCRYPTION_HEADER = 'Proc-Type:'.b.freeze
      PUBLIC_KEY_BLOCK  = /[DR]SA PUBLIC KEY/n

      # Answers OpenSSL's question for a pass phrase with "none".
      NO_PASS_PHRASE = proc {}

      # Could OpenSSL ask for a pass phrase to read this value? For the readers
      # that take no password, so the text is all there is to go by.
      #
      # An encrypted block names itself in a "Proc-Type:" header. A NUL counts
      # as well: OpenSSL drops the rest of a header line after one, line break
      # included, so the name can be spread over two lines. No PEM text has a
      # NUL. Wider than needed on purpose: a certificate next to an encrypted
      # private key is refused too.
      #
      # @param value [Object] what a caller passes to OpenSSL
      # @return [Boolean]
      def self.may_prompt?(value)
        text = pem_text(value)
        return false if text.nil?

        text.include?(ENCRYPTION_HEADER) || text.include?("\0")
      end

      # @return [String, nil] the bytes, or nil when there is no PEM block. An
      #   object that converts to DER is never read as PEM.
      def self.pem_text(value)
        return if value.respond_to?(:to_der)

        text = String.try_convert(value)&.b
        text if text&.include?(PEM_BEGIN)
      end

      # @raise [OpenSSL::X509::CertificateError]
      def self.check_certificate!(value)
        return unless may_prompt?(value)

        raise OpenSSL::X509::CertificateError, 'encrypted PEM is not accepted for a certificate'
      end

      # OpenSSL::X509::Certificate.new
      module CertificateInitialize
        def initialize(*args)
          PemPromptGuard.check_certificate!(args.first) unless args.empty?
          super
        end
      end

      # OpenSSL::X509::Certificate.load (and .load_file, which calls it)
      module CertificateLoad
        def load(value)
          PemPromptGuard.check_certificate!(value)
          super
        end
      end

      # OpenSSL::PKey.read. The gem calls a block for the pass phrase if there
      # is one. A caller's own password or block works as before.
      module KeyRead
        def read(*, &block)
          super(*, &(block || NO_PASS_PHRASE))
        end
      end

      # OpenSSL::PKey::RSA.new and the other key classes, for a value to read.
      # Key generation does not come through here.
      module KeyInitialize
        def initialize(*args, &block)
          # RSA and DSA read their own public key block first, and that read
          # takes no block.
          if PemPromptGuard.pem_text(args.first)&.match?(PUBLIC_KEY_BLOCK) && PemPromptGuard.may_prompt?(args.first)
            raise OpenSSL::PKey::PKeyError, 'encrypted PEM is not accepted for a public key'
          end

          super(*args, &(block || NO_PASS_PHRASE))
        end
      end

      OpenSSL::X509::Certificate.prepend(CertificateInitialize)
      OpenSSL::X509::Certificate.singleton_class.prepend(CertificateLoad)
      OpenSSL::PKey.singleton_class.prepend(KeyRead)
      [OpenSSL::PKey::RSA, OpenSSL::PKey::DSA, OpenSSL::PKey::EC, OpenSSL::PKey::DH].each do |key_class|
        key_class.prepend(KeyInitialize)
      end
    end
  end
end
