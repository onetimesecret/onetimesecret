# spec/unit/onetime/security/certificate_prompt_guard_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'pty'
require 'rbconfig'
require 'timeout'
require 'onetime/security/certificate_prompt_guard'

# OpenSSL asks for a pass phrase on the terminal of the process, so whether it
# asks can only be seen from outside. The examples under "in a process with a
# terminal" run a child on a pseudo terminal and read what it writes. A parse
# in this process says nothing about that: with no terminal and an empty stdin
# OpenSSL gives up at once and raises the same error class.
RSpec.describe Onetime::Security::CertificatePromptGuard do
  let(:encrypted_pem) do
    <<~PEM
      -----BEGIN CERTIFICATE-----
      Proc-Type: 4,ENCRYPTED
      DEK-Info: AES-128-CBC,00112233445566778899AABBCCDDEEFF

      #{['x' * 48].pack('m0')}
      -----END CERTIFICATE-----
    PEM
  end

  let(:certificate) do
    OpenSSL::X509::Certificate.new.tap do |cert|
      key             = OpenSSL::PKey::RSA.new(2048)
      cert.version    = 2
      cert.serial     = 1
      cert.subject    = cert.issuer = OpenSSL::X509::Name.parse('/CN=guard.example')
      cert.not_before = Time.now - 60
      cert.not_after  = Time.now + 3600
      cert.public_key = key
      cert.sign(key, OpenSSL::Digest.new('SHA256'))
    end
  end

  describe 'in this process' do
    let(:refused) { [OpenSSL::X509::CertificateError, /encrypted PEM is not accepted/] }

    it 'refuses an encrypted PEM block in .new, .load and .load_file' do
      expect { OpenSSL::X509::Certificate.new(encrypted_pem) }.to raise_error(*refused)
      expect { OpenSSL::X509::Certificate.load(encrypted_pem) }.to raise_error(*refused)

      Tempfile.create('encrypted-cert') do |file|
        file.write(encrypted_pem)
        file.flush
        expect { OpenSSL::X509::Certificate.load_file(file.path) }.to raise_error(*refused)
      end
    end

    it 'refuses it behind bytes that are not PEM, in any encoding' do
      ["\x30\x82\xFF\n".b, "caf\u00e9\n", "\xFF\n"].each do |prefix|
        value = prefix.b + encrypted_pem.b
        [value, value.dup.force_encoding('UTF-8')].each do |text|
          expect { OpenSSL::X509::Certificate.new(text) }.to raise_error(*refused)
        end
      end
    end

    it 'parses PEM, DER, a certificate object and an open file as before' do
      expect(OpenSSL::X509::Certificate.new(certificate.to_pem)).to eq(certificate)
      expect(OpenSSL::X509::Certificate.new(certificate.to_der)).to eq(certificate)
      expect(OpenSSL::X509::Certificate.new(certificate)).to eq(certificate)
      expect(OpenSSL::X509::Certificate.load(certificate.to_pem)).to eq([certificate])

      Tempfile.create('cert') do |file|
        file.write(certificate.to_pem)
        file.rewind
        expect(OpenSSL::X509::Certificate.new(file)).to eq(certificate)
      end
    end

    it 'leaves the empty constructor and other invalid values to OpenSSL' do
      expect(OpenSSL::X509::Certificate.new.version).to eq(0)
      expect { OpenSSL::X509::Certificate.new('junk') }
        .to raise_error(OpenSSL::X509::CertificateError) { |ex| expect(ex.message).not_to include('encrypted PEM') }
      expect { OpenSSL::X509::Certificate.new(nil) }.to raise_error(TypeError)
    end
  end

  describe 'in a process with a terminal' do
    let(:guard_file) { File.expand_path('../../../../lib/onetime/security/certificate_prompt_guard.rb', __dir__) }

    # Runs the script with PEM set to the encrypted block. Returns what the
    # child wrote, up to its end or to the pass phrase prompt, whichever comes
    # first. The child is killed in both cases.
    def output_of(script, guard: true)
      source  = +"$stdout.sync = true\nPEM = #{encrypted_pem.dump}\n"
      source << "require #{guard_file.dump}\n" if guard
      source << script

      output = +''
      PTY.spawn(RbConfig.ruby, '-e', source) do |reader, _writer, pid|
        Timeout.timeout(60) do
          output << reader.readpartial(4096) until output.include?('pass phrase')
        end
      rescue Errno::EIO, EOFError
        nil # the child ended
      ensure
        begin
          Process.kill('KILL', pid)
        rescue Errno::ESRCH
          nil
        end
      end
      output
    end

    # The control. If it fails, OpenSSL no longer asks and the guard can go.
    it 'is asked for a pass phrase without the guard' do
      output = output_of("require 'openssl'\nOpenSSL::X509::Certificate.new(PEM)", guard: false)

      expect(output).to include('pass phrase')
    end

    it 'is not asked with the guard' do
      output = output_of(<<~RUBY)
        begin
          OpenSSL::X509::Certificate.new(PEM)
        rescue OpenSSL::X509::CertificateError
          puts 'refused'
        end
      RUBY

      expect(output.strip).to eq('refused')
    end

    it 'is not asked by webauthn for the certificate of a passkey attestation' do
      output = output_of(<<~RUBY)
        require 'webauthn'
        statement = WebAuthn::AttestationStatement::Packed.new({ 'alg' => -7, 'sig' => 'x', 'x5c' => [PEM] }, WebAuthn.configuration.relying_party)
        begin
          statement.send(:certificates)
        rescue OpenSSL::X509::CertificateError
          puts 'refused'
        end
      RUBY

      expect(output.strip).to end_with('refused')
      expect(output).not_to include('pass phrase')
    end

    it 'is not asked by ruby-saml for the certificate inside a response' do
      output = output_of(<<~RUBY)
        require 'ruby-saml'
        xml = '<r xmlns:ds="http://www.w3.org/2000/09/xmldsig#"><ds:X509Certificate>' + [PEM].pack('m0') + '</ds:X509Certificate></r>'
        document = XMLSecurity::SignedDocument.new(xml)
        puts document.validate_document('00', true).inspect
        puts document.errors.inspect
      RUBY

      expect(output).to include('false', 'Document Certificate Error')
      expect(output).not_to include('pass phrase')
    end
  end
end
