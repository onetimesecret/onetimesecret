# spec/unit/onetime/security/pem_prompt_guard_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'pty'
require 'rbconfig'
require 'tempfile'
require 'timeout'
require 'onetime/security/pem_prompt_guard'

# OpenSSL asks for a pass phrase on the terminal of the process, so whether it
# asks can only be seen from outside. The examples under "in a process with a
# terminal" run a child on a pseudo terminal and read what it writes. A read in
# this process says nothing about that: with no terminal and an empty stdin
# OpenSSL gives up at once and raises the same error class.
RSpec.describe Onetime::Security::PemPromptGuard do
  def encrypted_block(label, header = "Proc-Type: 4,ENCRYPTED\n")
    "-----BEGIN #{label}-----\n#{header}DEK-Info: AES-128-CBC,00112233445566778899AABBCCDDEEFF\n\n" \
      "#{['x' * 48].pack('m0')}\n-----END #{label}-----\n"
  end

  let(:split_header) { "Proc-\0x\nType: 4,ENCRYPTED\n" }
  let(:encrypted_cert) { encrypted_block('CERTIFICATE') }
  let(:split_cert) { encrypted_block('CERTIFICATE', split_header) }
  let(:rsa_key) { OpenSSL::PKey::RSA.new(2048) }

  let(:certificate) do
    OpenSSL::X509::Certificate.new.tap do |cert|
      cert.version    = 2
      cert.serial     = 1
      cert.subject    = cert.issuer = OpenSSL::X509::Name.parse('/CN=guard.example')
      cert.not_before = Time.now - 60
      cert.not_after  = Time.now + 3600
      cert.public_key = rsa_key
      cert.sign(rsa_key, OpenSSL::Digest.new('SHA256'))
    end
  end

  describe 'certificates in this process' do
    let(:refused) { [OpenSSL::X509::CertificateError, /encrypted PEM is not accepted/] }

    it 'refuses an encrypted PEM block in .new, .load and .load_file' do
      expect { OpenSSL::X509::Certificate.new(encrypted_cert) }.to raise_error(*refused)
      expect { OpenSSL::X509::Certificate.load(encrypted_cert) }.to raise_error(*refused)

      Tempfile.create('encrypted-cert') do |file|
        file.write(encrypted_cert)
        file.flush
        expect { OpenSSL::X509::Certificate.load_file(file.path) }.to raise_error(*refused)
      end
    end

    it 'refuses it behind bytes that are not PEM, in any encoding' do
      ["\x30\x82\xFF\n".b, "caf\u00e9\n", "\xFF\n"].each do |prefix|
        value = prefix.b + encrypted_cert.b
        [value, value.dup.force_encoding('UTF-8')].each do |text|
          expect { OpenSSL::X509::Certificate.new(text) }.to raise_error(*refused)
        end
      end
    end

    it 'reads PEM, DER, a certificate object and an open file as before' do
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

  describe 'keys in this process' do
    let(:encrypted_key) { rsa_key.to_pem(OpenSSL::Cipher.new('aes-128-cbc'), 'correct horse') }

    it 'reads an encrypted key with the password or block of the caller' do
      [OpenSSL::PKey.method(:read), OpenSSL::PKey::RSA.method(:new)].each do |reader|
        expect(reader.call(encrypted_key, 'correct horse').to_der).to eq(rsa_key.to_der)
        expect(reader.call(encrypted_key) { 'correct horse' }.to_der).to eq(rsa_key.to_der)
        expect { reader.call(encrypted_key) }.to raise_error(OpenSSL::PKey::PKeyError)
      end
    end

    it 'reads plain keys and generates keys as before' do
      ec_key = OpenSSL::PKey::EC.generate('prime256v1')

      expect(OpenSSL::PKey.read(rsa_key.to_pem).to_der).to eq(rsa_key.to_der)
      expect(OpenSSL::PKey::RSA.new(rsa_key.public_to_der).public_to_der).to eq(rsa_key.public_to_der)
      expect(OpenSSL::PKey::EC.new(ec_key.to_pem).to_der).to eq(ec_key.to_der)
      expect(OpenSSL::PKey::EC.new('prime256v1').group.curve_name).to eq('prime256v1')
      expect(OpenSSL::PKey::EC.new(ec_key.group).group.curve_name).to eq('prime256v1')
      expect(OpenSSL::PKey.generate_key('ED25519').oid).to eq('ED25519')
    end
  end

  describe 'in a process with a terminal' do
    let(:lib_dir) { File.expand_path('../../../../lib', __dir__) }

    # Runs the script and returns what the child wrote, up to its end or to the
    # pass phrase prompt, whichever comes first. The child is killed in both
    # cases.
    def output_of(script, guard: true)
      source  = +"$stdout.sync = true\nrequire 'openssl'\n$LOAD_PATH.unshift(#{lib_dir.dump})\n"
      source << "require 'onetime/security/pem_prompt_guard'\n" if guard
      source << "def report\n  puts \"result: \#{yield.inspect}\"\nrescue StandardError => ex\n  puts \"refused: \#{ex.class}\"\nend\n"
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
      [
        "OpenSSL::X509::Certificate.new(#{encrypted_cert.dump})",
        "OpenSSL::X509::Certificate.new(#{split_cert.dump})",
        "OpenSSL::PKey.read(#{encrypted_block('RSA PRIVATE KEY').dump})",
        "OpenSSL::PKey::RSA.new(#{encrypted_block('RSA PUBLIC KEY').dump})",
      ].each do |read|
        expect(output_of("report { #{read} }", guard: false)).to include('pass phrase'), read
      end
    end

    it 'is not asked for a certificate, also with a header split by a NUL' do
      [encrypted_cert, split_cert].each do |pem|
        output = output_of("report { OpenSSL::X509::Certificate.new(#{pem.dump}) }")

        expect(output.strip).to eq('refused: OpenSSL::X509::CertificateError')
      end
    end

    it 'is not asked for a key' do
      pkcs8 = rsa_key.private_to_pem(OpenSSL::Cipher.new('aes-128-cbc'), 'correct horse')
      pems  = [pkcs8] + ['RSA PRIVATE KEY', 'RSA PUBLIC KEY', "RSA PUBLIC KEY\0x", 'DSA PUBLIC KEY', 'EC PRIVATE KEY'].flat_map do |label|
        [encrypted_block(label), encrypted_block(label, split_header)]
      end
      output = output_of(<<~RUBY)
        #{pems.map(&:dump).join(",\n").then { |list| "pems = [#{list}]" }}
        readers = [OpenSSL::PKey.method(:read)] + [OpenSSL::PKey::RSA, OpenSSL::PKey::DSA, OpenSSL::PKey::EC, OpenSSL::PKey::DH].map { |c| c.method(:new) }
        pems.product(readers).each { |pem, reader| report { reader.call(pem) } }
      RUBY

      expect(output).not_to include('pass phrase')
      expect(output.scan(/^refused: /).size).to eq(pems.size * 5), output
    end

    it 'is not asked by webauthn for the certificate of an attestation' do
      [encrypted_cert, split_cert].each do |pem|
        output = output_of(<<~RUBY)
          require 'webauthn'
          statement = WebAuthn::AttestationStatement::Packed.new({ 'alg' => -7, 'sig' => 'x', 'x5c' => [#{pem.dump}] }, WebAuthn.configuration.relying_party)
          report { statement.send(:certificates) }
        RUBY

        expect(output.strip).to end_with('refused: OpenSSL::X509::CertificateError')
      end
    end

    it 'is not asked for the public key of a passkey' do
      pkcs8 = rsa_key.private_to_pem(OpenSSL::Cipher.new('aes-128-cbc'), 'correct horse')
      [encrypted_block('RSA PRIVATE KEY'), pkcs8].each do |pem|
        output = output_of(<<~RUBY)
          require 'cose'
          report { COSE::Key::OKP.new(alg: -7, crv: 6, x: "\\n" + #{pem.dump}).to_pkey }
        RUBY

        expect(output.strip).to end_with('refused: OpenSSL::PKey::PKeyError')
      end
    end

    it 'is not asked by ruby-saml for the certificate inside a response' do
      [encrypted_cert, split_cert].each do |pem|
        output = output_of(<<~RUBY)
          require 'ruby-saml'
          xml = '<r xmlns:ds="http://www.w3.org/2000/09/xmldsig#"><ds:X509Certificate>#{[pem].pack('m0')}</ds:X509Certificate></r>'
          document = XMLSecurity::SignedDocument.new(xml)
          report { [document.validate_document('00', true), document.errors] }
        RUBY

        expect(output).to include('result: [false, ["Document Certificate Error"]]')
        expect(output).not_to include('pass phrase')
      end
    end

    # saml.rb requires the guard itself: this file loads without the application.
    it 'is not asked for the IdP certificate of a SAML configuration' do
      [encrypted_cert, split_cert].each do |pem|
        output = output_of(<<~RUBY, guard: false)
          require 'onetime/sso_provider/saml'
          report { Onetime::SsoProvider::Saml.cert_problem(#{pem.dump}) }
        RUBY

        expect(output).to include('result: "IdP certificate does not parse as X.509"')
        expect(output).not_to include('pass phrase')
      end
    end
  end
end
