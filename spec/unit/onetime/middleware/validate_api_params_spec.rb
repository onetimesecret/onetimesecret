# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'onetime/middleware/validate_api_params'
require 'onetime/middleware/validate_multipart'

RSpec.describe Onetime::Middleware::ValidateAPIParams, :aggregate_failures do
  let(:downstream) { ->(_env) { [200, {}, ['ok']] } }
  let(:middleware) { described_class.new(downstream) }

  def env_for(query: '', body: '', type: nil, path: '/status', mount: '/api/v3')
    Rack::MockRequest.env_for(path, method: 'POST', input: body).merge(
      'SCRIPT_NAME' => mount, 'QUERY_STRING' => query, 'CONTENT_TYPE' => type,
    )
  end

  def expect_bad_request(env, message)
    allow(downstream).to receive(:call).and_call_original
    status, headers, body = middleware.call(env)
    expect(downstream).not_to have_received(:call)
    expect(status).to eq(400)
    expect(headers).to include('content-type' => 'application/json', 'cache-control' => 'private, no-store')
    expect(JSON.parse(body.join)).to eq('message' => message)
  end

  it 'rejects type-conflicting queries before downstream parameter consumers' do
    expect_bad_request(env_for(query: 'x=one&x[]=two'), 'Invalid query parameters')
  end

  it 'rejects invalid percent encoding using a raw Rack query' do
    expect_bad_request(env_for(query: 'x=%ZZ'), 'Invalid query parameters')
  end

  it 'rejects Rack nesting errors without rescuing arbitrary RangeErrors' do
    expect_bad_request(env_for(query: "x#{'[x]' * 40}=value"), 'Invalid query parameters')
  end

  it 'allows valid array/hash queries rather than deciding operation-level types' do
    env = env_for(query: 'scope[]=org&filter[x]=domain')
    expect(middleware.call(env).first).to eq(200)
    expect(Rack::Request.new(env).GET).to eq('scope' => ['org'], 'filter' => { 'x' => 'domain' })
  end

  it 'rejects malformed JSON without exposing input or parser diagnostics' do
    expect_bad_request(env_for(body: '{"private-value":', type: 'application/json'), 'Invalid JSON request body')
  end

  it 'rejects JSON that nests deeper than the limit, and rewinds the input' do
    limit = Onetime::JsonRequestBody::MAX_NESTING
    env   = env_for(body: ('[' * (limit + 1)) + (']' * (limit + 1)), type: 'application/json')
    expect_bad_request(env, 'Invalid JSON request body')
    expect(env['rack.input'].pos).to eq(0)

    allowed = env_for(body: ('[' * limit) + (']' * limit), type: 'application/json')
    expect(described_class.new(->(_env) { [200, {}, []] }).call(allowed).first).to eq(200)
  end

  it 'rewinds malformed JSON input even when rejecting it' do
    env = env_for(body: '{', type: 'application/json')
    expect(middleware.call(env).first).to eq(400)
    expect(env['rack.input'].pos).to eq(0)
  end

  [false, nil, 3, 'text', [], { 'secret' => { 'secret' => 'content' } }].each do |value|
    it "preserves valid JSON #{value.inspect} and leaves the input for the existing parser" do
      body = JSON.generate(value)
      env  = env_for(body: body, type: 'application/json')
      allow(downstream).to receive(:call) do |received|
        expect(received['rack.input'].read).to eq(body)
        expect(received).not_to have_key('rack.request.form_hash')
        [200, {}, []]
      end
      expect(middleware.call(env).first).to eq(200)
      expect(downstream).to have_received(:call)
    end
  end

  it 'rejects type-conflicting form bodies' do
    expect_bad_request(env_for(body: 'x=one&x[]=two', type: 'application/x-www-form-urlencoded'), 'Invalid form parameters')
  end

  it 'rejects malformed form percent encoding' do
    expect_bad_request(env_for(body: 'x=%ZZ', type: 'application/x-www-form-urlencoded'), 'Invalid form parameters')
  end

  # Rack raises a plain ArgumentError for this body, not a Rack::BadRequest.
  unclassified_form_body = 'x=1&a[][%E9]=1&a[][%E9]=2'

  it 'reproduces: Rack does not classify every parse error of a form body' do
    env = env_for(body: unclassified_form_body, type: 'application/x-www-form-urlencoded')
    expect { Rack::Request.new(env).POST }.to raise_error(ArgumentError) { |ex| expect(ex).not_to be_a(Rack::BadRequest) }
  end

  it 'rejects a form body whose parse error Rack does not classify' do
    env = env_for(body: unclassified_form_body, type: 'application/x-www-form-urlencoded')
    expect_bad_request(env, 'Invalid form parameters')
    expect(env['rack.input'].pos).to eq(0)
  end

  ['%ZZ', 'x=one&x[]=two', unclassified_form_body].each do |body|
    it "rejects malformed implicit form data #{body.inspect} without Content-Type" do
      env = env_for(body: body)
      env.delete('CONTENT_TYPE')
      expect(env).not_to have_key('CONTENT_TYPE')
      expect_bad_request(env, 'Invalid form parameters')
      expect(env['rack.input'].pos).to eq(0)
    end
  end

  it 'preserves valid implicit form data and rewinds the input' do
    env = env_for(body: 'secret[secret]=body')
    env.delete('CONTENT_TYPE')
    expect(middleware.call(env).first).to eq(200)
    expect(env['rack.input'].pos).to eq(0)
    expect(Rack::Request.new(env).POST).to eq('secret' => { 'secret' => 'body' })
    expect(env).not_to have_key('CONTENT_TYPE')
  end

  it 'does not interpret a headerless PUT as implicit form data' do
    env = env_for(body: '%ZZ').merge('REQUEST_METHOD' => 'PUT')
    env.delete('CONTENT_TYPE')
    expect(middleware.call(env).first).to eq(200)
    expect(Rack::Request.new(env).POST).to eq({})
  end

  it 'preserves valid form data and rewinds the input' do
    env = env_for(body: 'secret[secret]=body', type: 'application/x-www-form-urlencoded')
    expect(middleware.call(env).first).to eq(200)
    expect(env['rack.input'].pos).to eq(0)
    expect(Rack::Request.new(env).POST).to eq('secret' => { 'secret' => 'body' })
  end

  # The checks of a body with a declared type are scoped to the three API
  # mounts. The query check is not: the locale middleware reads the query on
  # every route. Nor is the check of a POST body with no Content-Type: Rack
  # reads it as form data, and no mount answers a parse error of it.
  %w[/api/v1 /api/account /api/v30 /api/incoming-other /auth].each do |mount|
    it "leaves the body parser boundary to the application at #{mount}" do
      env = env_for(query: 'scope[]=org', body: '{', type: 'application/json', mount: mount)
      expect(middleware.call(env).first).to eq(200)
      expect(env['rack.input'].pos).to eq(0)
    end

    it "leaves a malformed form body to the application at #{mount}" do
      env = env_for(body: 'x=%ZZ', type: 'application/x-www-form-urlencoded', mount: mount)
      expect(middleware.call(env).first).to eq(200)
      expect(env).not_to have_key('rack.request.form_hash')
    end

    ['x=%ZZ', 'x=one&x[]=two', "x#{'[x]' * 40}=value"].each do |query|
      it "rejects the unparseable query #{query[0, 16].inspect} at #{mount}" do
        expect_bad_request(env_for(query: query, mount: mount), 'Invalid query parameters')
      end
    end

    ['%ZZ', 'x=one&x[]=two', unclassified_form_body].each do |body|
      it "rejects malformed implicit form data #{body.inspect} without Content-Type at #{mount}" do
        env = env_for(body: body, mount: mount)
        env.delete('CONTENT_TYPE')
        expect_bad_request(env, 'Invalid form parameters')
        expect(env['rack.input'].pos).to eq(0)
      end
    end

    it "preserves valid implicit form data and rewinds the input at #{mount}" do
      env = env_for(body: 'login=body', mount: mount)
      env.delete('CONTENT_TYPE')
      expect(middleware.call(env).first).to eq(200)
      expect(env['rack.input'].pos).to eq(0)
      expect(Rack::Request.new(env).POST).to eq('login' => 'body')
      expect(env).not_to have_key('CONTENT_TYPE')
    end

    it "does not read a headerless PUT body at #{mount}" do
      env = env_for(body: '%ZZ', mount: mount).merge('REQUEST_METHOD' => 'PUT')
      env.delete('CONTENT_TYPE')
      expect(middleware.call(env).first).to eq(200)
      expect(env).not_to have_key('rack.request.form_hash')
    end
  end

  %w[/ /reset-password /secret/abc123 /receipt/abc123].each do |path|
    it "rejects an unparseable query on the web page #{path} without reading the body" do
      env = env_for(query: 'key=sensitive-query&utm_campaign=50%', body: 'login=sensitive-body', mount: '', path: path)
      expect_bad_request(env, 'Invalid query parameters')
      expect(env['rack.input'].pos).to eq(0)
      expect(env).not_to have_key('rack.request.form_hash')
    end

    it "serves #{path} when the same query is percent-encoded" do
      env = env_for(query: 'key=sensitive-query&utm_campaign=50%25', mount: '', path: path)
      expect(middleware.call(env).first).to eq(200)
      expect(Rack::Request.new(env).GET).to eq('key' => 'sensitive-query', 'utm_campaign' => '50%')
    end
  end

  it 'recognizes an unmounted full API path' do
    expect_bad_request(env_for(query: 'x=%ZZ', mount: '', path: '/api/incoming/config'), 'Invalid query parameters')
  end

  it 'does not catch unexpected JSON parser failures' do
    allow(Familia::JsonSerializer).to receive(:parse).and_raise(RuntimeError, 'internal parser fault')
    expect { middleware.call(env_for(body: '{}', type: 'application/json')) }.to raise_error(RuntimeError, 'internal parser fault')
  end

  describe 'the answer to a page navigation' do
    let(:accept) { 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8' }

    def page_env(path, method: 'GET', query: 'key=sensitive-query&utm_campaign=50%', mount: '')
      env_for(query: query, mount: mount, path: path).merge('REQUEST_METHOD' => method, 'HTTP_ACCEPT' => accept)
    end

    %w[/ /secret/abc123 /reset-password /auth/verify-account].each do |path|
      it "answers a static page for an unparseable query at #{path}" do
        allow(downstream).to receive(:call).and_call_original
        status, headers, body = middleware.call(page_env(path))
        expect(downstream).not_to have_received(:call)
        expect(status).to eq(400)
        expect(headers).to include('content-type' => 'text/html; charset=utf-8', 'cache-control' => 'private, no-store')
        expect(body.join).to start_with('<!DOCTYPE html>').and include('<h1>Bad request</h1>', 'copy the full link')
        expect(body.join).not_to include('sensitive-query', 'utm_campaign', '50%')
      end
    end

    # The path can contain the key of a secret or a receipt.
    it 'answers the same page for every path' do
      bodies = %w[/secret/abc123 /receipt/def456 /].map { |path| middleware.call(page_env(path)).last.join }
      expect(bodies.uniq.size).to eq(1)
      expect(bodies.first).not_to include('abc123', 'def456')
    end

    # An application with a mount of its own gets the rest of the path: the
    # check reads the mount and the rest together.
    { '/auth' => '/sso/oidc/callback', '/billing' => '/plans' }.each do |mount, path|
      it "answers a page under the mount #{mount}" do
        status, headers, = middleware.call(page_env(path, mount: mount))
        expect(status).to eq(400)
        expect(headers['content-type']).to eq('text/html; charset=utf-8')
      end
    end

    # The page is for a client that prefers text/html to application/json. A
    # wildcard range does not name text/html.
    {
      'TEXT/HTML' => true,
      'text/html;q=0.9, application/json;q=0.5' => true,
      'text/html, image/gif, */*;q=0.2' => true,
      nil => false,
      '*/*' => false,
      'application/json, text/plain, */*' => false,
      'application/json;profile="text/html"' => false,
      'text/plain;note="plain,text/html,other"' => false,
      'text/plain;note="a\",text/html,b"' => false,
      'text/html;note="plain;q=0"' => true,
      'application/json, text/html;q=0' => false,
      'text/html;q=0, application/json' => false,
      'text/html;charset=utf-8;q=0' => false,
      'text/html; q = 0' => false,
      'application/json, text/html' => false,
      'text/html;q=0.5, application/json;q=0.9' => false,
      'application/xhtml+xml' => false,
      'text/htmlx' => false,
      ', ;q=1,' => false,
    }.each do |header, page|
      it "answers #{page ? 'a page' : 'JSON'} for the Accept header #{header.inspect}" do
        env              = page_env('/secret/abc123')
        if header
          env['HTTP_ACCEPT'] = header
        else
          env.delete('HTTP_ACCEPT')
        end
        status, headers, = middleware.call(env)
        expect(status).to eq(400)
        expect(headers['content-type']).to eq(page ? 'text/html; charset=utf-8' : 'application/json')
      end
    end

    # This answer is made above the error handling of the application.
    it 'answers JSON, and does not raise, for an Accept header that is not valid text' do
      ["text/html\xFF, application/json", "\xFF\xFE;q=\xFF", (+"text/html\xFF").force_encoding('UTF-8')].each do |header|
        env = page_env('/secret/abc123').merge('HTTP_ACCEPT' => header)
        expect_bad_request(env, 'Invalid query parameters')
      end
    end

    # The address of the page can contain a key. The page must not pass it on
    # as a referrer, and it sets the security headers that the application
    # sets for its own pages further down the stack.
    it 'sets the security headers of the page and sends no referrer' do
      _status, headers, body = middleware.call(page_env('/reset-password'))
      expect(headers).to include(
        'referrer-policy' => 'no-referrer',
        'x-content-type-options' => 'nosniff',
        'content-security-policy' => "default-src 'none'; img-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
      )
      expect(body.join).to include('<a href="/" rel="noreferrer">')
    end

    # A middleware above adds headers to the answer.
    it 'gives each page a header set of its own' do
      _status, first,  = middleware.call(page_env('/'))
      first['x-added'] = 'by a middleware above'
      _status, second, = middleware.call(page_env('/'))
      expect(second).not_to include('x-added')
    end

    %w[/api/v1/share /api/v2/status /api/account/account /api].each do |path|
      it "keeps the JSON answer at #{path} for a client that accepts HTML" do
        expect_bad_request(page_env(path), 'Invalid query parameters')
      end
    end

    it 'keeps the JSON answer for a client that does not accept HTML' do
      env = page_env('/secret/abc123').merge('HTTP_ACCEPT' => 'application/json')
      expect_bad_request(env, 'Invalid query parameters')
    end

    it 'does not treat a path that only starts with the letters api as the API' do
      status, headers, = middleware.call(page_env('/apiary'))
      expect(status).to eq(400)
      expect(headers['content-type']).to eq('text/html; charset=utf-8')
    end

    it 'sends no body for HEAD' do
      status, headers, body = middleware.call(page_env('/secret/abc123', method: 'HEAD'))
      expect(status).to eq(400)
      expect(headers['content-type']).to eq('text/html; charset=utf-8')
      expect(body).to eq([])
    end

    it 'answers a page for a form body with no Content-Type' do
      env                   = env_for(body: '%ZZ', mount: '', path: '/signin').merge('HTTP_ACCEPT' => accept)
      env.delete('CONTENT_TYPE')
      status, headers, body = middleware.call(env)
      expect(status).to eq(400)
      expect(headers['content-type']).to eq('text/html; charset=utf-8')
      expect(body.join).to include('Go back and try again')
    end

    # Other middleware answers with .bad_request too, with its own message.
    it 'answers a page with the general text for a message that has no text of its own' do
      env                   = page_env('/signin', query: '')
      status, headers, body = described_class.bad_request(env, 'Invalid JSON request body')
      expect(status).to eq(400)
      expect(headers['content-type']).to eq('text/html; charset=utf-8')
      expect(body.join).to include(described_class::BODY_TEXT)
      expect(body.join).not_to include('Invalid JSON request body')
    end
  end

  it 'does not catch arbitrary query consumer errors' do
    env     = env_for
    request = instance_double(Rack::Request)
    allow(Rack::Request).to receive(:new).with(env).and_return(request)
    allow(request).to receive(:GET).and_raise(ArgumentError, 'internal query fault')
    expect { middleware.call(env) }.to raise_error(ArgumentError, 'internal query fault')
  end

  it 'does not catch input IO failures' do
    env               = env_for(type: 'application/json')
    input             = instance_double(StringIO)
    allow(input).to receive(:read).and_raise(IOError, 'unavailable input')
    allow(input).to receive(:rewind)
    env['rack.input'] = input
    expect { middleware.call(env) }.to raise_error(IOError, 'unavailable input')
  end

  [Rack::QueryParser::ParameterTypeError, Familia::SerializerError, Redis::CannotConnectError].each do |error|
    it "does not classify downstream #{error} as a client parsing failure" do
      allow(downstream).to receive(:call).and_raise(error, 'downstream failure')
      expect { middleware.call(env_for) }.to raise_error(error, 'downstream failure')
    end
  end

  # The query check wraps the parse only. An error with the same class that
  # comes from the application below is the application's to answer.
  ['/auth', ''].each do |mount|
    it "does not classify a downstream parse error below #{mount.empty? ? 'the web root' : mount} as a client parsing failure" do
      allow(downstream).to receive(:call).and_raise(Rack::QueryParser::ParameterTypeError, 'downstream failure')
      expect { middleware.call(env_for(mount: mount)) }
        .to raise_error(Rack::QueryParser::ParameterTypeError, 'downstream failure')
    end
  end

  describe 'composition at the existing multipart boundary' do
    let(:multipart_boundary) { Onetime::Middleware::ValidateMultipart.new(downstream) }
    let(:multipart) { "--boundary\r\nContent-Disposition: form-data; name=\"secret\"\r\n\r\ncontent\r\n--boundary--\r\n" }

    it 'still parses and memoizes valid multipart before validating its query' do
      env = env_for(body: multipart, type: 'multipart/form-data; boundary=boundary')
      allow(downstream).to receive(:call) do |received|
        expect(Rack::Request.new(received).POST).to eq('secret' => 'content')
        expect(received['rack.input'].pos).to eq(0)
        [200, {}, []]
      end
      expect(multipart_boundary.call(env).first).to eq(200)
      expect(downstream).to have_received(:call)
    end

    it 'rejects a malformed query even with a valid multipart body' do
      env                   = env_for(body: multipart, type: 'multipart/form-data; boundary=boundary', query: 'x=%ZZ')
      allow(downstream).to receive(:call).and_call_original
      status, headers, body = multipart_boundary.call(env)
      expect(downstream).not_to have_received(:call)
      expect(status).to eq(400)
      expect(headers['cache-control']).to eq('private, no-store')
      expect(JSON.parse(body.join)).to eq('message' => 'Invalid query parameters')
    end

    it 'uses the established multipart message with API cache policy' do
      env                   = env_for(body: 'broken', type: 'multipart/form-data')
      status, headers, body = multipart_boundary.call(env)
      expect(status).to eq(400)
      expect(headers['content-type']).to eq('application/json')
      expect(headers['cache-control']).to eq('private, no-store')
      expect(JSON.parse(body.join)['message']).to start_with('Invalid multipart request:')
    end

    it 'does not change the existing non-API multipart error response' do
      env                   = env_for(body: 'broken', type: 'multipart/form-data', mount: '', path: '/share')
      status, headers, body = multipart_boundary.call(env)
      expect(status).to eq(400)
      expect(headers).to eq('Content-Type' => 'application/json')
      expect(JSON.parse(body.join)['message']).to start_with('Invalid multipart request:')
    end
  end

  it 'omits content on HEAD parser failures' do
    env                   = env_for(query: 'x=%ZZ').merge('REQUEST_METHOD' => 'HEAD')
    status, headers, body = middleware.call(env)
    expect(status).to eq(400)
    expect(headers['cache-control']).to eq('private, no-store')
    expect(body).to eq([])
  end
end
