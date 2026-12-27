# spec/unit/onetime/middleware/validate_multipart_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'onetime/middleware/validate_multipart'

# ValidateMultipart (#4283)
#
# The downstream stand-in app reads Rack::Request#params, which is exactly
# what Otto::Locale::Middleware does on every request — the first param
# read in the real stack, and the frame the Sentry 500s (BACKEND-AD/AR)
# were raised from. Each rejection example first shows the raw failure
# mode against the bare downstream app (the repro), then shows the
# middleware converting it into a 400.
RSpec.describe Onetime::Middleware::ValidateMultipart do
  let(:boundary) { 'AaB03x' }

  let(:downstream) do
    lambda { |env|
      params = Rack::Request.new(env).params
      [200, { 'content-type' => 'application/json' }, [JSON.generate(params)]]
    }
  end

  let(:middleware) { described_class.new(downstream) }

  def multipart_body(fields = { 'secret' => 'hello world' })
    fields.map { |name, value|
      "--#{boundary}\r\nContent-Disposition: form-data; name=\"#{name}\"\r\n\r\n#{value}\r\n"
    }.join << "--#{boundary}--\r\n"
  end

  def env_for(content_type:, body: '', content_length: :auto, method: 'POST')
    env = {
      'REQUEST_METHOD' => method,
      'CONTENT_TYPE' => content_type,
      'PATH_INFO' => '/share',
      'QUERY_STRING' => '',
      'rack.input' => StringIO.new(body.dup),
    }
    content_length          = body.bytesize.to_s if content_length == :auto
    env['CONTENT_LENGTH']   = content_length unless content_length.nil?
    env
  end

  def parsed_body(response)
    JSON.parse(response[2].join)
  end

  # A request with one file part. The block, when given, replaces Rack's
  # tempfile factory: the hook Rack calls, inside the parse, to store the
  # part.
  def file_part_env(&factory)
    body = "--#{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.txt\"\r\n\r\nhello\r\n--#{boundary}--\r\n"
    env_for(content_type: "multipart/form-data; boundary=#{boundary}", body: body)
      .merge('rack.multipart.tempfile_factory' => factory)
  end

  describe 'empty multipart body without Content-Length' do
    let(:env) do
      env_for(
        content_type: "multipart/form-data; boundary=#{boundary}",
        body: '',
        content_length: nil,
      )
    end

    it 'reproduces: Rack raises EmptyContentError from the first params read' do
      expect { downstream.call(env) }.to raise_error(Rack::Multipart::EmptyContentError)
    end

    it 'is rejected with a 400 instead of raising' do
      status, _headers, _body = middleware.call(env)
      expect(status).to eq(400)
    end
  end

  describe 'declared boundary never appears in the body (BACKEND-AR shape)' do
    # BOUNDARY_START_LIMIT is 16KB: junk beyond that without the declared
    # boundary makes the parser give up rather than buffer unboundedly.
    let(:env) do
      env_for(
        content_type: "multipart/form-data; boundary=#{boundary}",
        body: 'x' * (17 * 1024),
      )
    end

    it 'reproduces: Rack raises "multipart boundary not found within limit"' do
      expect { downstream.call(env) }
        .to raise_error(Rack::Multipart::BoundaryTooLongError, /boundary not found within limit/)
    end

    it 'is rejected with a 400 instead of raising' do
      status, _headers, _body = middleware.call(env)
      expect(status).to eq(400)
    end
  end

  describe 'body shorter than Content-Length' do
    let(:env) do
      env_for(
        content_type: "multipart/form-data; boundary=#{boundary}",
        body: multipart_body[0, 20],
        content_length: '4096',
      )
    end

    it 'reproduces: Rack raises EOFError for the truncated body' do
      expect { downstream.call(env) }.to raise_error(EOFError)
    end

    it 'is rejected with a 400 instead of raising' do
      status, _headers, _body = middleware.call(env)
      expect(status).to eq(400)
    end
  end

  describe 'multipart Content-Type without a boundary parameter' do
    let(:env) do
      env_for(content_type: 'multipart/form-data', body: multipart_body)
    end

    it 'reproduces: Rack silently parses the multipart body as urlencoded garbage' do
      response = downstream.call(env)
      expect(response[0]).to eq(200)
      # No exception, but no 'secret' field either — the raw multipart
      # syntax was fed through the urlencoded parser. This is what reached
      # V1 /share as "You did not provide anything to share" (BACKEND-AH).
      expect(parsed_body(response)).not_to have_key('secret')
    end

    it 'is rejected with a 400 and an explanatory message' do
      status, headers, body = middleware.call(env)
      expect(status).to eq(400)
      expect(headers['Content-Type']).to eq('application/json')
      expect(JSON.parse(body.join)['message']).to match(/boundary/)
    end

    it 'rejects a duplicated boundary parameter with a 400' do
      # parse_boundary raises (Rack::BadRequest-tagged) rather than
      # returning nil for boundary parameters Rack refuses outright.
      dup_env = env_for(
        content_type: "multipart/form-data; boundary=#{boundary}; boundary=evil",
        body: multipart_body,
      )
      status, _headers, _body = middleware.call(dup_env)
      expect(status).to eq(400)
    end
  end

  describe 'multipart request with Content-Length: 0' do
    let(:env) do
      env_for(
        content_type: "multipart/form-data; boundary=#{boundary}",
        body: '',
        content_length: '0',
      )
    end

    it 'reproduces: Rack short-circuits to empty params without raising' do
      response = downstream.call(env)
      expect(response[0]).to eq(200)
      expect(parsed_body(response)).to eq({})
    end

    it 'is rejected with a 400' do
      status, _headers, _body = middleware.call(env)
      expect(status).to eq(400)
    end
  end

  describe 'multipart request with an empty-string Content-Length' do
    # Spec-invalid (Rack SPEC: digits-only when present), but if a server
    # ever forwards it, Rack's own parse treats ''.to_i == 0 the same as
    # an explicit zero and never multipart-parses the body — it falls back
    # to urlencoded-parsing the raw multipart syntax into garbage params
    # with no usable fields (the BACKEND-AH shape). Rejecting up front is
    # the honest answer; passing it through could never succeed.
    let(:env) do
      env_for(
        content_type: "multipart/form-data; boundary=#{boundary}",
        body: multipart_body,
        content_length: '',
      )
    end

    it 'reproduces: Rack drops every field without raising' do
      response = downstream.call(env)
      expect(response[0]).to eq(200)
      expect(parsed_body(response)).not_to have_key('secret')
    end

    it 'is rejected with a 400' do
      status, _headers, _body = middleware.call(env)
      expect(status).to eq(400)
    end
  end

  # Rack tags the parse errors it classifies as client-caused with
  # Rack::BadRequest. Some part headers make its parser raise an error it
  # does not classify; each case names the class the installed Rack raises.
  # No handler sits above this middleware: an exception that leaves it is an
  # empty 500 for the client, and the web server logs the raw request path.
  describe 'a part that makes Rack raise an error it does not classify' do
    def part_body(head, value)
      "--#{boundary}\r\n#{head.join("\r\n")}\r\n\r\n".b << value.b << "\r\n--#{boundary}--\r\n".b
    end

    field = 'Content-Disposition: form-data; name=continue'
    [
      [
        'a text part labelled charset=utf-16', Encoding::CompatibilityError,
        ['Content-Type: text/plain; charset=utf-16', field], 'true'.encode(Encoding::UTF_16)
      ],
      [
        'a charset parameter without a value', NoMethodError,
        ['Content-Type: text/plain; charset', field], 'true'
      ],
      [
        'a Content-Disposition without parameters', NoMethodError,
        ['Content-Disposition: form-data'], 'true'
      ],
      [
        'an extended filename with bytes that are not valid UTF-8', ArgumentError,
        ["Content-Disposition: form-data; name=file; filename*=UTF-8''\xFF\xFE"], 'true'
      ],
      [
        'an ISO-2022-JP text part with an invalid byte sequence', Encoding::InvalidByteSequenceError,
        ['Content-Type: text/plain; charset=iso-2022-jp', field], "\e$B\xFF\xFF"
      ],
    ].each do |label, error_class, head, value|
      describe label do
        let(:env) do
          env_for(content_type: "multipart/form-data; boundary=#{boundary}", body: part_body(head, value))
        end

        it "reproduces: Rack raises #{error_class}, which is not a Rack::BadRequest" do
          expect { downstream.call(env) }.to raise_error(error_class) { |error|
            expect(error.class).to eq(error_class)
            expect(error).not_to be_a(Rack::BadRequest)
          }
        end

        it 'is rejected with a 400 before the app runs' do
          allow(downstream).to receive(:call).and_call_original

          status, _headers, body = middleware.call(env)

          expect(status).to eq(400)
          expect(JSON.parse(body.join)).to eq('message' => 'Invalid multipart request: multipart request body could not be parsed')
          expect(downstream).not_to have_received(:call)
          expect(env['rack.input'].pos).to eq(0)
        end
      end
    end

    it 'rejects any other StandardError that the parse raises' do
      allow(downstream).to receive(:call).and_call_original
      env = file_part_env { |_filename, _content_type| raise KeyError, 'not a class the parser raises' }

      status, _headers, _body = middleware.call(env)

      expect(status).to eq(400)
      expect(downstream).not_to have_received(:call)
    end
  end

  # A failure to read the input or to store an uploaded file is a server
  # fault, not a malformed request, so it is not answered with a 400.
  describe 'an I/O failure during the parse' do
    it 'raises a failure to store an uploaded file' do
      env = file_part_env { |_filename, _content_type| raise Errno::ENOSPC }

      expect { middleware.call(env) }.to raise_error(Errno::ENOSPC)
    end

    it 'raises a failure to read the input' do
      env = env_for(content_type: "multipart/form-data; boundary=#{boundary}", body: multipart_body)
      allow(env['rack.input']).to receive(:read).and_raise(IOError, 'closed stream')

      expect { middleware.call(env) }.to raise_error(IOError, 'closed stream')
    end

    # Rack::Multipart::MultipartPartLimitError is an Errno::EMFILE that Rack
    # tags as a client error.
    # Each call gets its own request: a second parse of one input would
    # start at the end of the body and fail for a different reason.
    it 'still rejects more file parts than Rack allows with a 400' do
      allow(Rack::Utils).to receive(:multipart_file_limit).and_return(1)

      expect { downstream.call(file_part_env) }.to raise_error(Rack::Multipart::MultipartPartLimitError)

      env = file_part_env
      expect(middleware.call(env).first).to eq(400)
      expect(env[Rack::RACK_REQUEST_FORM_ERROR]).to be_a(Rack::Multipart::MultipartPartLimitError)
    end
  end

  describe 'a well-formed multipart request' do
    let(:env) do
      env_for(
        content_type: "multipart/form-data; boundary=#{boundary}",
        body: multipart_body('secret' => 'hello world', 'ttl' => '3600'),
      )
    end

    it 'passes through with all fields visible downstream' do
      status, _headers, _body = response = middleware.call(env)
      expect(status).to eq(200)
      expect(parsed_body(response)).to eq('secret' => 'hello world', 'ttl' => '3600')
    end

    it 'memoizes the parsed params into the env' do
      middleware.call(env)
      expect(env['rack.request.form_hash']).to include('secret' => 'hello world')
    end

    it 'rewinds rack.input before calling downstream' do
      body_seen = nil
      probe     = described_class.new(lambda { |e|
        body_seen = e['rack.input'].read
        [200, {}, []]
      })

      probe.call(env)

      expect(body_seen).to eq(multipart_body('secret' => 'hello world', 'ttl' => '3600'))
    end
  end

  describe 'rejection log line' do
    it 'logs the full mount path with any secret key redacted' do
      key    = 'abcdef0123456789secretkey'
      logger = instance_double(SemanticLogger::Logger)
      allow(Onetime).to receive(:get_logger).with('ValidateMultipart').and_return(logger)

      env = env_for(content_type: "multipart/form-data; boundary=#{boundary}", body: 'no boundary here')
        .merge('SCRIPT_NAME' => '/api/v1', 'PATH_INFO' => "/secret/#{key}")

      expect(logger).to receive(:warn).with(
        'Rejected malformed multipart request',
        hash_including(path: '/api/v1/secret/[REDACTED]'),
      )

      status, = described_class.new(downstream).call(env)
      expect(status).to eq(400)
    end

    # The class tells an operator which parser failure it was. The message
    # stays out: it can quote bytes of the body.
    it 'adds the class of an error Rack does not classify, and nothing else of the request' do
      key    = 'abcdef0123456789secretkey'
      logger = instance_double(SemanticLogger::Logger)
      allow(Onetime).to receive(:get_logger).with('ValidateMultipart').and_return(logger)

      body = "--#{boundary}\r\nContent-Type: text/plain; charset=iso-2022-jp\r\n" \
             "Content-Disposition: form-data; name=continue\r\n\r\n\e$B\xFF\xFF\r\n--#{boundary}--\r\n".b
      env  = env_for(content_type: "multipart/form-data; boundary=#{boundary}", body: body)
        .merge('SCRIPT_NAME' => '/api/v2', 'PATH_INFO' => "/secret/#{key}/reveal")

      logged = nil
      allow(logger).to receive(:warn) { |_message, payload| logged = payload }

      status, = described_class.new(downstream).call(env)

      expect(status).to eq(400)
      expect(logger).to have_received(:warn).with('Rejected malformed multipart request', anything).once
      expect(logged.keys).to eq(%i[reason path method content_type content_length error error_at])
      expect(logged).to include(
        reason: 'multipart request body could not be parsed',
        path: '/api/v2/secret/[REDACTED]/reveal',
        method: 'POST',
        content_type: "multipart/form-data; boundary=#{boundary}",
        content_length: body.bytesize.to_s,
        error: 'Encoding::InvalidByteSequenceError',
      )
      # The place in Rack's parser, as a file name and a line number.
      expect(logged[:error_at]).to match(/\Aparser\.rb:\d+\z/)
    end

    # A fault of the host can raise inside the parse with the class of a
    # parser failure. The place of the raise separates the two.
    it 'logs where an unclassified error was raised' do
      logger = instance_double(SemanticLogger::Logger)
      allow(Onetime).to receive(:get_logger).with('ValidateMultipart').and_return(logger)
      logged = nil
      allow(logger).to receive(:warn) { |_message, payload| logged = payload }
      env    = file_part_env { |_filename, _content_type| raise ArgumentError, 'could not find a temporary directory' }

      status, = described_class.new(downstream).call(env)

      expect(status).to eq(400)
      expect(logged).to include(error: 'ArgumentError')
      expect(logged[:error_at]).to match(/\A#{Regexp.escape(File.basename(__FILE__))}:\d+\z/)
      expect(logged.to_s).not_to include('temporary directory')
    end

    it 'logs no error class for a failure Rack classifies' do
      logger = instance_double(SemanticLogger::Logger)
      allow(Onetime).to receive(:get_logger).with('ValidateMultipart').and_return(logger)

      env = env_for(content_type: "multipart/form-data; boundary=#{boundary}", body: 'no boundary here')

      expect(logger).to receive(:warn).with(
        'Rejected malformed multipart request',
        {
          reason: 'multipart request body could not be parsed',
          path: '/share',
          method: 'POST',
          content_type: "multipart/form-data; boundary=#{boundary}",
          content_length: '16',
        },
      )

      status, = described_class.new(downstream).call(env)
      expect(status).to eq(400)
    end
  end

  describe 'non-multipart requests' do
    it 'does not touch a JSON POST' do
      env      = env_for(content_type: 'application/json', body: '{"secret":"hi"}')
      original = env['rack.input']

      # Probe downstream instead of the params-reading app: reading params
      # is itself what memoizes rack.request.form_hash, so the check for
      # "middleware did not parse" must happen before any downstream read.
      parsed_at_entry = nil
      probe = described_class.new(lambda { |e|
        parsed_at_entry = e.key?('rack.request.form_hash')
        [200, {}, []]
      })

      status, _headers, _body = probe.call(env)

      expect(status).to eq(200)
      expect(parsed_at_entry).to be(false)
      expect(env['rack.input']).to equal(original)
      expect(env['rack.input'].pos).to eq(0)
    end

    it 'does not touch a GET without a body' do
      env = {
        'REQUEST_METHOD' => 'GET',
        'PATH_INFO' => '/share',
        'QUERY_STRING' => '',
        'rack.input' => StringIO.new,
      }
      status, _headers, _body = middleware.call(env)
      expect(status).to eq(200)
    end

    it 'leaves unparseable multipart subtypes alone' do
      # Rack never body-parses multipart/alternative, so neither do we.
      env = env_for(content_type: 'multipart/alternative', body: 'anything')
      status, _headers, _body = middleware.call(env)
      expect(status).to eq(200)
    end
  end
end
