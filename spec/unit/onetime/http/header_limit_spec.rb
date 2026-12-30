# spec/unit/onetime/http/header_limit_spec.rb
#
# frozen_string_literal: true

# The byte limit on response status lines and headers, and the two fetchers
# that use it, with the body caps that only a real response can test.
#
# Hermetic but not stubbed at Net::HTTP: a server on a loopback socket in this
# process sends the responses, because the limit depends on how Net::HTTP and
# Net::BufferedIO read a real socket.
#
# RUN (always via the lane runner, see AGENTS.md):
#   tests/lanes/run unit --only spec/unit/onetime/http/header_limit_spec.rb

require 'spec_helper'
require 'openssl'
require 'socket'
require 'zlib'
require_relative '../../../../lib/onetime/http/header_limit'
require_relative '../../../../lib/onetime/http/safe_fetch'
require_relative '../../../../lib/onetime/sso_provider/discovery_fetcher'

RSpec.describe Onetime::Http::HeaderLimit do
  # What a server offers past the limit. A client that stops at the limit
  # leaves nearly all of it unsent.
  flood_bytes = 8 * 1024 * 1024
  # The limit, one 16 KiB read, and what the kernel's socket buffers take.
  # The server's send buffer can take a few MiB on loopback, so it is made
  # small below. The client's receive buffer grows while it reads, and more on
  # a busy host: CI measured up to 1.6 MB here. So the bound is half the flood,
  # which a client without the limit still exceeds.
  sent_at_most = flood_bytes / 2

  host = 'fetch.example.com'

  # A key and a self-signed certificate for +host+, built once for the file.
  tls_key  = OpenSSL::PKey::EC.generate('prime256v1')
  tls_cert = OpenSSL::X509::Certificate.new.tap do |cert|
    cert.version    = 2
    cert.serial     = 1
    cert.subject    = OpenSSL::X509::Name.parse("/CN=#{host}")
    cert.issuer     = cert.subject
    cert.public_key = tls_key
    cert.not_before = Time.now - 3600
    cert.not_after  = Time.now + 86_400
    extensions      = OpenSSL::X509::ExtensionFactory.new(cert, cert)
    cert.add_extension(extensions.create_extension('basicConstraints', 'CA:TRUE', true))
    cert.add_extension(extensions.create_extension('subjectAltName', "DNS:#{host}"))
    cert.sign(tls_key, OpenSSL::Digest.new('SHA256'))
  end

  # Answers each connection with the next script: an array of strings, each
  # [string, repeat]. Counts connections and the bytes the client accepted.
  let(:server_class) do
    Class.new do
      attr_reader :port, :connections, :sent

      def initialize(scripts, tls: nil)
        @scripts     = scripts
        @connections = 0
        @sent        = 0
        @listener    = TCPServer.new('127.0.0.1', 0)
        @listener.setsockopt(Socket::SOL_SOCKET, Socket::SO_SNDBUF, 64 * 1024)
        @port   = @listener.addr[1]
        @tls    = tls
        @thread = Thread.new { serve }
      end

      def close
        @thread.kill
        @thread.join
        @listener.close
      end

      private

      def serve
        loop do
          client        = @listener.accept
          @connections += 1
          answer(client, @scripts[@connections - 1] || @scripts.last)
        rescue SystemCallError, IOError, OpenSSL::SSL::SSLError
          next # the client hung up, which is what the limit does
        ensure
          client&.close
        end
      end

      def answer(client, script)
        client = OpenSSL::SSL::SSLSocket.new(client, @tls).tap(&:accept) if @tls
        nil until client.gets.to_s.chomp.empty?
        script.each do |data, times|
          times.times { @sent += client.write(data) }
        end
      ensure
        client.close if @tls
      end
    end
  end

  # WebMock's Net::HTTP reads the whole body before it yields the response,
  # which would hide whether a fetcher stops early. No example here dials
  # anything but the loopback server.
  around do |example|
    WebMock.disable!
    example.run
  ensure
    WebMock.enable!
  end

  def serve(*scripts, tls: nil)
    @server = server_class.new(scripts, tls: tls)
  end

  after { @server&.close }

  attr_reader :server

  ok_head      = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n"
  kib          = 'a' * 1024
  flood_repeat = flood_bytes / 1024
  # One small complete gzip stream, then data that belongs to no stream.
  after_gzip   = [["Content-Encoding: gzip\r\nConnection: close\r\n\r\n#{Zlib.gzip('{}')}", 1], [kib, flood_repeat]]

  describe '.apply' do
    def get(&)
      http = Net::HTTP.new('127.0.0.1', server.port, nil)
      described_class.apply(http)
      http.request(Net::HTTP::Get.new('/'), &)
    end

    it 'leaves an ordinary response alone' do
      serve([["#{ok_head}X-Test: yes\r\n\r\n{}", 1]])

      response = get

      expect(response.body).to eq('{}')
      expect(response['X-Test']).to eq('yes')
    end

    it 'accepts headers just under the limit' do
      serve([[ok_head, 1], ["X-Pad: #{kib}\r\n", 60], ["\r\n{}", 1]])

      expect(get.body).to eq('{}')
    end

    it 'refuses headers that end just over the limit' do
      serve([[ok_head, 1], ["X-Pad: #{kib}\r\n", 64], ["\r\n{}", 1]])

      expect { get }.to raise_error(described_class::Exceeded)
    end

    it 'does not count the body' do
      size = described_class::MAX_BYTES * 4
      serve([["HTTP/1.1 200 OK\r\nContent-Length: #{size}\r\nConnection: close\r\n\r\n", 1], [kib, size / 1024]])

      expect(get.body.bytesize).to eq(size)
    end

    it 'does not count the data of a chunked body' do
      serve([
        ["HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n", 1],
        ["400\r\n#{kib}\r\n", 256],
        ["0\r\n\r\n", 1],
      ])

      expect(get.body.bytesize).to eq(256 * 1024)
    end

    it 'does not add up the size lines of many small chunks' do
      chunks = described_class::MAX_BYTES / 2
      serve([
        ["HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n", 1],
        ["1\r\na\r\n" * 1024, chunks / 1024],
        ["0\r\n\r\n", 1],
      ])

      expect(get.body.bytesize).to eq(chunks)
    end

    {
      'a status line without an end' => [['HTTP/1.1 200 ', 1], [kib, flood_repeat]],
      'a header line without an end' => [["HTTP/1.1 200 OK\r\nX-Pad: ", 1], [kib, flood_repeat]],
      'headers without an end' => [["HTTP/1.1 200 OK\r\n", 1], ["X-Pad: #{kib}\r\n", flood_repeat]],
      'interim responses without an end' => [["HTTP/1.1 100 Continue\r\nX-Pad: #{kib}\r\n\r\n", flood_repeat]],
      'a chunk-size line without an end' => [
        ["HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1;", 1], [kib, flood_repeat]
      ],
      'trailers without an end' => [
        ["HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n", 1], ["X-Pad: #{kib}\r\n", flood_repeat]
      ],
    }.each do |name, script|
      it "stops at #{name}, without a second request" do
        serve(script)

        expect { get }.to raise_error(described_class::Exceeded)
        expect(server.connections).to eq(1)
        expect(server.sent).to be < sent_at_most
      end
    end
  end

  context 'with the fetchers' do
    let(:tls) do
      OpenSSL::SSL::SSLContext.new.tap do |context|
        context.key  = tls_key
        context.cert = tls_cert
      end
    end

    before do
      # Let the guard dial the loopback server, and trust its certificate.
      allow(Onetime::Http::Guard).to receive_messages(resolve_addresses: ['127.0.0.1'], blocked_ip?: false)
      store = OpenSSL::X509::Store.new.tap { |trust| trust.add_cert(tls_cert) }
      allow(Net::HTTP).to receive(:new).and_wrap_original do |original, *args|
        original.call(*args).tap { |http| http.cert_store = store }
      end
    end

    describe Onetime::SsoProvider::DiscoveryFetcher do
      def fetch
        described_class.new(open_timeout: 5, read_timeout: 5).fetch("https://#{host}:#{server.port}/doc")
      end

      define_method(:host) { host }

      it 'still fetches a document' do
        serve([["#{ok_head}\r\n{}", 1]], tls: tls)

        expect(fetch).to have_attributes(status: :ok, body: '{}')
      end

      it 'reports :error for a status line without an end' do
        serve([['HTTP/1.1 200 ', 1], [kib, flood_repeat]], tls: tls)

        result = fetch

        expect(result.status).to eq(:error)
        expect(result.error).to be_a(Onetime::Http::HeaderLimit::Exceeded)
        expect(server.connections).to eq(1)
        expect(server.sent).to be < sent_at_most
      end

      it 'applies the body cap to data after the end of a gzip stream' do
        serve([["HTTP/1.1 200 OK\r\n", 1], *after_gzip], tls: tls)

        expect(fetch.status).to eq(:too_large)
        expect(server.sent).to be < sent_at_most
      end
    end

    describe Onetime::Http::SafeFetch do
      define_method(:host) { host }

      # SafeFetch dials port 443 only; that check has its own tests.
      def fetch
        fetcher = described_class.new(timeout: 5, max_bytes: 100 * 1024, max_redirects: 1, allowed_content_types: [])
        allow(fetcher).to receive(:enforce_scheme_and_port!)
        fetcher.get_html("https://#{host}:#{server.port}/")
      end

      it 'still follows a redirect' do
        serve(
          [["HTTP/1.1 302 Found\r\nLocation: /next\r\nContent-Length: 5\r\nConnection: close\r\n\r\nmoved", 1]],
          [["#{ok_head}\r\nhi", 1]],
          tls: tls,
        )

        expect(fetch).to eq('hi')
      end

      it 'raises ResponseTooLarge for a status line without an end' do
        serve([['HTTP/1.1 200 ', 1], [kib, flood_repeat]], tls: tls)

        expect { fetch }.to raise_error(described_class::ResponseTooLarge)
        expect(server.connections).to eq(1)
        expect(server.sent).to be < sent_at_most
      end

      { 'page' => "200 OK\r\n", 'redirect' => "302 Found\r\nLocation: /next\r\n" }.each do |name, head|
        it "applies the body cap to data after the end of a gzip stream in a #{name}" do
          serve([["HTTP/1.1 #{head}", 1], *after_gzip], tls: tls)

          expect { fetch }.to raise_error(described_class::ResponseTooLarge)
          expect(server.sent).to be < sent_at_most
        end
      end

      it 'applies the body cap to a redirect' do
        serve([["HTTP/1.1 302 Found\r\nLocation: /next\r\nConnection: close\r\n\r\n", 1], [kib, flood_repeat]], tls: tls)

        expect { fetch }.to raise_error(described_class::ResponseTooLarge)
        expect(server.connections).to eq(1)
        expect(server.sent).to be < sent_at_most
      end
    end
  end
end
