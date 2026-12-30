# spec/unit/onetime/middleware/cookie_tossing_spec.rb
#
# frozen_string_literal: true

# RISK-2026-08-14-COOKIE-TOSSING / #4466: the session cookie may appear once
# on a request. The rack level (a duplicate never yields an authenticated
# 200, in either order) is pinned in
# spec/integration/full/customer_session_continuation_baseline_spec.rb and
# apps/web/auth/spec/integration/full_mfa/mfa_session_rotation_spec.rb.

require 'spec_helper'
require 'rack/mock'
require 'rack/utf8_sanitizer'
require 'onetime/middleware/cookie_tossing'

RSpec.describe Onetime::Middleware::CookieTossing do
  let(:downstream) { ->(_env) { [200, { 'content-type' => 'text/plain' }, ['downstream ran']] } }
  let(:middleware) { described_class.new(downstream) }

  def request(cookie_header, path: '/api/account/', host: nil, detected_host: nil)
    env = Rack::MockRequest.env_for(path, Rack::DetectHost.result_field_name => detected_host)
    env['HTTP_HOST'] = host if host
    env['HTTP_COOKIE'] = cookie_header unless cookie_header.nil?
    env['rack.errors'] = StringIO.new
    middleware.call(env)
  end

  def set_cookie_lines(headers)
    Array(headers['set-cookie']).flat_map { |line| line.to_s.split("\n") }
  end

  describe 'the cookie name' do
    it 'defaults to the configured session cookie, the one Onetime::Session::RackStore is mounted with' do
      expect(middleware.options[:session_key]).to eq(Onetime.session_config['key'])
      expect(middleware.options[:session_key]).to eq('onetime.session')
    end

    it 'honours an explicit session_key' do
      expect(described_class.new(downstream, session_key: 'other.session').options[:session_key]).to eq('other.session')
    end
  end

  describe 'one session cookie' do
    it 'passes the request through' do
      status, _headers, body = request('onetime.session=abc')

      expect(status).to eq(200)
      expect(body.to_a.join).to eq('downstream ran')
    end

    it 'passes a request without cookies through' do
      status, = request(nil)

      expect(status).to eq(200)
    end

    it 'does not care about other repeated cookie names' do
      status, = request('onetime.session=abc; locale=en; locale=fr')

      expect(status).to eq(200)
    end

    # rack-protection 4.2.1 decodes every other cookie's name with
    # Rack::Utils.unescape, which raises ArgumentError on an invalid escape;
    # unhandled, one stray malformed cookie would 500 every request.
    it 'ignores a cookie whose name is not valid percent-encoding' do
      status, _headers, body = request('onetime.session=abc; %=x')

      expect(status).to eq(200)
      expect(body.to_a.join).to eq('downstream ran')
    end

    it 'still refuses a duplicate beside a malformed name' do
      expect(request('%=x; onetime.session=a; onetime.session=b').first).to eq(403)
    end

    it 'passes a header with empty pieces between its separators' do
      ['a=1;; onetime.session=abc', 'a=1; ; onetime.session=abc', '; onetime.session=abc', 'onetime.session=abc;;x=1'].each do |header|
        status, _headers, body = request(header)

        expect(status).to eq(200), header
        expect(body.to_a.join).to eq('downstream ran')
      end
    end
  end

  describe 'a repeated session cookie' do
    it 'refuses the request without running the app' do
      ran = false
      app = described_class.new(lambda { |_env|
        ran = true
        [200, {}, []]
      })
      status, _headers, body = app.call(Rack::MockRequest.env_for('/', 'HTTP_COOKIE' => 'onetime.session=a; onetime.session=b'))

      expect(status).to eq(403)
      expect(body.to_a.join).not_to include('downstream')
      expect(ran).to be(false)
    end

    # Two planted cookies and the browser's own.
    it 'refuses three session cookies' do
      expect(request('onetime.session=a; onetime.session=b; onetime.session=c').first).to eq(403)
    end

    it 'refuses it whichever cookie comes first' do
      expect(request('onetime.session=a; onetime.session=b').first).to eq(403)
      expect(request('onetime.session=b; onetime.session=a').first).to eq(403)
    end

    it 'refuses a percent-encoded spelling of the name' do
      expect(request('onetime.session=a; onetime%2Esession=b').first).to eq(403)
    end

    # The gem's clear: an empty cookie with domain = request host, expires at
    # the epoch, one per prefix of the request path. With no detected host
    # (as here), the request host is Rack's.
    it 'clears the offending cookie for the request host, per path prefix' do
      _status, headers, = request('onetime.session=a; onetime.session=b', path: '/api/account/', host: 'eu.example.com')
      lines = set_cookie_lines(headers)

      # The gem walks Pathname#descend over request.path, so the deepest
      # prefix keeps the request path's trailing slash.
      %w[/ /api /api/account/].each do |path|
        expect(lines).to include(match(/\Aonetime\.session=;.*domain=eu\.example\.com;.*path=#{Regexp.escape(path)};.*expires=Thu, 01 Jan 1970 00:00:00 GMT/i))
      end
    end

    # A tossed cookie is set with a parent Domain= attribute, which the gem's
    # host-scoped clear never touches. The same clear for each parent domain
    # is what lets one 403 remove the planted cookie and the legitimate one,
    # so the next request starts a fresh session.
    it 'also clears the offending cookie for every parent domain with at least two labels' do
      _status, headers, = request('onetime.session=a; onetime.session=b', path: '/api/account/', host: 'a.b.example.com')
      lines = set_cookie_lines(headers)

      %w[a.b.example.com b.example.com example.com].each do |domain|
        %w[/ /api /api/account/].each do |path|
          expect(lines).to include(match(/\Aonetime\.session=;.*domain=#{Regexp.escape(domain)};.*path=#{Regexp.escape(path)};/i))
        end
      end
      expect(lines).not_to include(match(/domain=com;/i))
    end

    # Behind a proxy that rewrites Host to its origin target, Rack's host is
    # that target; the browser holds its cookies for the host it addressed,
    # which is the one DetectHost resolved.
    it 'clears for the host DetectHost resolved, not the Host header, when there is one' do
      _status, headers, = request(
        'onetime.session=a; onetime.session=b',
        path: '/auth',
        host: 'origin.internal.example.net',
        detected_host: 'secrets.acme.example.com',
      )
      domains           = set_cookie_lines(headers).map { |line| line[/domain=([^;]+)/i, 1] }.uniq

      expect(domains).to eq(%w[secrets.acme.example.com acme.example.com example.com])
    end

    it 'clears only for the host itself on a single-label or IP-literal host' do
      %w[localhost 127.0.0.1].each do |host|
        _status, headers, = request('onetime.session=a; onetime.session=b', host: host)
        lines = set_cookie_lines(headers)

        expect(lines).not_to be_empty
        expect(lines).to all(match(/domain=#{Regexp.escape(host)};/i))
      end
    end
  end

  # One clear per name, domain and path, and the request supplies all three.
  describe 'the size of a refusal' do
    let(:repeated) { 'onetime.session=a; onetime.session=b' }

    # Percent-encoded spellings of the session name: one per subset of its
    # characters, so all of them are different.
    def spellings(count)
      name = 'onetime.session'
      (1..count).map do |bits|
        name.each_char.with_index.map { |char, i| bits[i] == 1 ? format('%%%02X', char.ord) : char }.join
      end
    end

    def cookie_names(headers)
      set_cookie_lines(headers).map { |line| line[/\A[^=]+/] }.uniq
    end

    # Sizes just above the limits, so that the example fails without them and
    # does not use up the memory of the test process.
    it 'has a limit when names, domains and paths are all many' do
      status, headers, = request(
        spellings(40).map { |name| "#{name}=1" }.join('; '),
        path: '/a' * 40,
        host: "#{'a.' * 40}example.com",
      )
      lines            = set_cookie_lines(headers)

      expect(status).to eq(403)
      expect(lines.size).to eq(described_class::MAX_CLEARS)
      expect(cookie_names(headers).size).to eq(1)
    end

    it 'has the same limit when only the names are many' do
      status, headers, = request(spellings(2_000).map { |name| "#{name}=1" }.join('; '), path: '/', host: 'example.com')

      expect(status).to eq(403)
      expect(set_cookie_lines(headers).size).to eq(described_class::MAX_CLEARS)
    end

    it 'clears the shortest paths of a path with many segments' do
      status, headers, = request(repeated, path: '/a' * 2_000, host: 'example.com')
      paths            = set_cookie_lines(headers).map { |line| line[/path=([^;]+)/i, 1] }

      expect(status).to eq(403)
      expect(paths).to eq(['/', *(1..15).map { |depth| '/a' * depth }])
    end

    it 'does not walk the whole path to find them' do
      expect(Pathname).to receive(:new).at_least(:once).with(satisfy { |path| path.bytesize < 40 }).and_call_original

      expect(middleware.cookie_paths('/a' * 2_000).size).to eq(16)
    end

    it 'leaves out a path that is too long for a Path attribute' do
      _status, headers, = request(repeated, path: "/a/#{'b' * 1_021}/#{'c' * 2_000}", host: 'example.com')
      paths             = set_cookie_lines(headers).map { |line| line[/path=([^;]+)/i, 1] }

      expect(paths).to eq(['/', '/a', "/a/#{'b' * 1_021}"])
    end

    it 'clears the host and the shortest parent domains of a host with many labels' do
      host              = "#{(1..40).map { |i| "l#{i}" }.join('.')}.example.com"
      _status, headers, = request(repeated, path: '/', host: host)
      domains           = set_cookie_lines(headers).map { |line| line[/domain=([^;]+)/i, 1] }

      expect(domains.size).to eq(32)
      expect(domains.first).to eq(host)
      expect(domains.last(2)).to eq(%w[l40.example.com example.com])
    end

    it 'clears every parent domain of a host with ten labels' do
      _status, headers, = request(repeated, path: '/', host: 'a.b.c.d.e.f.g.h.example.com')

      expect(set_cookie_lines(headers).size).to eq(9)
    end

    it 'refuses a host that is too long for a DNS name, with no clears' do
      status, headers, = request(repeated, path: '/', host: "#{'a.' * 5_000}example.com")

      expect(status).to eq(403)
      expect(set_cookie_lines(headers)).to be_empty
    end

    it 'clears every path of the deepest routes' do
      path              = '/api/colonel/organizations/o1/members/m1/entitlements/overrides/x'
      _status, headers, = request(repeated, path: path, host: 'example.com')
      paths             = set_cookie_lines(headers).map { |line| line[/path=([^;]+)/i, 1] }

      expect(paths.size).to eq(10)
      expect(paths.last).to eq(path)
    end

    # About as many cookies as a browser keeps for one site.
    it 'clears 180 names in one refusal' do
      names             = spellings(180)
      _status, headers, = request(names.map { |name| "#{name}=1" }.join('; '), path: '/', host: 'eu.example.com')

      expect(cookie_names(headers)).to eq(names)
    end

    # What a browser does: it drops the cookies that a refusal clears and
    # sends the others again.
    it 'clears other names at each refusal when there are more than the limit' do
      names    = spellings(1_100)
      refusals = 0

      until names.empty? || refusals > 5
        status, headers, = request(names.map { |name| "#{name}=1" }.join('; '), path: '/', host: 'example.com')
        expect(status).to eq(403)

        names    -= cookie_names(headers)
        refusals += 1
      end

      expect(refusals).to eq(3)
    end
  end

  # A browser separates cookies with `;` only and sends a comma as part of
  # the value. Rack::Utils.parse_cookies_header, the reader behind the
  # session's Rack::Request#cookies, splits the header the same way, so the
  # text after a comma is never a cookie that the browser stores or that
  # the session reads.
  describe 'a comma in a cookie value' do
    it 'is not the start of a cookie with an encoded session name' do
      header                = 'theme=,onetime%2Esession=1'
      status, headers, body = request(header)

      expect(Rack::Utils.parse_cookies_header(header).keys).to eq(%w[theme])
      expect(status).to eq(200)
      expect(body.to_a.join).to eq('downstream ran')
      expect(set_cookie_lines(headers)).to be_empty
    end

    it 'is not the start of a second session cookie' do
      header           = 'theme=,onetime.session=1; onetime.session=abc'
      status, headers, = request(header)

      expect(Rack::Utils.parse_cookies_header(header)).to eq('theme' => ',onetime.session=1', 'onetime.session' => 'abc')
      expect(status).to eq(200)
      expect(set_cookie_lines(headers)).to be_empty
    end

    it 'leaves a value made of `=` and `,` pairs as one value' do
      expect(request('prefs=a=1,b=2,onetime.session=3; onetime.session=abc').first).to eq(200)
      expect(request('onetime.session=abc; prefs=a=1,onetime%2Esession=2,b=3').first).to eq(200)
    end

    # One cookie to the session, with a value that is not a session id.
    it 'reads a session cookie with a comma in its value as one cookie' do
      header = 'onetime.session=a, onetime.session=b'

      expect(Rack::Utils.parse_cookies_header(header)).to eq('onetime.session' => 'a, onetime.session=b')
      expect(request(header).first).to eq(200)
    end

    it 'still refuses and clears a repeated session cookie beside comma values' do
      status, headers, body = request('theme=a,b; onetime.session=a; prefs=,; onetime.session=b', path: '/', host: 'eu.example.com')
      lines                 = set_cookie_lines(headers)

      expect(status).to eq(403)
      expect(body.to_a.join).not_to include('downstream')
      expect(lines.map { |line| line[/\A[^=]+/] }.uniq).to eq(%w[onetime.session])
      expect(lines.map { |line| line[/domain=([^;]+)/i, 1] }).to eq(%w[eu.example.com example.com])
    end

    it 'still refuses and clears a separate cookie with an encoded session name' do
      status, headers, body = request('theme=a,b; onetime%2Esession=evil', path: '/', host: 'eu.example.com')
      lines                 = set_cookie_lines(headers)

      expect(status).to eq(403)
      expect(body.to_a.join).not_to include('downstream')
      expect(lines.map { |line| line[/\A[^=]+/] }.uniq).to eq(%w[onetime%2Esession])
      expect(lines.map { |line| line[/domain=([^;]+)/i, 1] }).to eq(%w[eu.example.com example.com])
    end
  end

  # Rack::UTF8Sanitizer runs below this middleware and makes a `;` of each
  # comma in the Cookie header, so the header is a different one when the
  # response comes back.
  describe 'a downstream that rewrites the Cookie header' do
    let(:downstream) do
      Rack::UTF8Sanitizer.new(
        lambda do |env|
          @header_below = env['HTTP_COOKIE']
          [200, { 'content-type' => 'text/plain' }, ['downstream ran']]
        end,
      )
    end

    ['theme=,onetime%2Esession=1', 'theme=,onetime.session=1'].each do |cookie|
      it "clears no cookie on a request that passes: #{cookie}" do
        status, headers, body = request("onetime.session=abc; #{cookie}", path: '/a', host: 'eu.example.com')

        expect(status).to eq(200)
        expect(body.to_a.join).to eq('downstream ran')
        expect(@header_below).to match(/; onetime\.session=1\z/)
        expect(set_cookie_lines(headers)).to be_empty
      end
    end

    it 'decides again for each request' do
      expect(request('onetime.session=a; onetime.session=b').first).to eq(403)
      expect(request('onetime.session=a').first).to eq(200)
    end
  end

  # A web server joins several Cookie lines with a comma. Read at `;` only,
  # the first line can lose its last cookie to the join and keep its session
  # cookie, so the repeat would go unseen and the first session would load.
  describe 'two Cookie lines joined with a comma' do
    let(:first_id) { 'a' * 64 }
    let(:second_id) { 'b' * 64 }

    {
      'a cookie after the first session cookie' => 'onetime.session=%s; x=1, onetime.session=%s',
      'a semicolon after the first session cookie' => 'onetime.session=%s; , onetime.session=%s',
      'a cookie with no value before the comma' => 'onetime.session=%s; x, onetime.session=%s',
      'the session cookie last on the first line' => 'onetime.session=%s, onetime.session=%s',
      'a cookie before the first session cookie' => 'x=1, onetime.session=%s; onetime.session=%s',
      'no space after the comma' => 'onetime.session=%s; x=1,onetime.session=%s',
    }.each do |label, header|
      it "refuses a session id on each line and clears the cookie: #{label}" do
        status, headers, body = request(format(header, first_id, second_id), path: '/', host: 'eu.example.com')
        lines                 = set_cookie_lines(headers)

        expect(status).to eq(403)
        expect(body.to_a.join).not_to include('downstream')
        expect(lines.map { |line| line[/\A[^=]+/] }.uniq).to eq(%w[onetime.session])
        expect(lines.map { |line| line[/domain=([^;]+)/i, 1] }).to eq(%w[eu.example.com example.com])
      end
    end

    it 'refuses an encoded session name on the second line and clears that name' do
      status, headers, = request("onetime.session=#{first_id}; x=1, onetime%2Esession=#{second_id}", path: '/')

      expect(status).to eq(403)
      expect(set_cookie_lines(headers).map { |line| line[/\A[^=]+/] }.uniq).to eq(%w[onetime%2Esession])
    end

    # The session reads what follows the comma as part of another cookie, and
    # finds no session cookie of its own: there is no repeat.
    it 'passes a session id after a comma when there is no session cookie' do
      header = "x=1, onetime.session=#{first_id}"

      expect(Rack::Utils.parse_cookies_header(header).keys).to eq(%w[x])
      expect(request(header).first).to eq(200)
    end

    # `+` decodes to a space, so the decoded name is not the configured one.
    it 'refuses the repeat for a session name that changes when it is decoded' do
      custom = described_class.new(downstream, session_key: 'my+session')
      env    = Rack::MockRequest.env_for('/')
      env['HTTP_COOKIE'] = "my+session=#{first_id}; x=1, my+session=#{second_id}"
      env['rack.errors'] = StringIO.new

      status, headers, = custom.call(env)

      expect(status).to eq(403)
      expect(set_cookie_lines(headers)).to all(start_with('my+session='))
    end

    it 'passes a session id after a comma under another name' do
      expect(request("onetime.session=#{first_id}; x=1, other=#{second_id}").first).to eq(200)
    end

    it 'checks a header with many commas' do
      commas = ', ' * 50_000

      expect(request("onetime.session=#{first_id}; x=#{commas}").first).to eq(200)
      expect(request("onetime.session=#{first_id}; x=#{commas}onetime.session=#{second_id}").first).to eq(403)
    end
  end

  # Every header is checked, whatever its size or bytes: an error raised
  # here has no handler above it, and the client gets an empty 500.
  describe 'a Cookie header of any size or content' do
    let(:many_cookies) { Array.new(5_000) { |i| "c#{i}=1" }.join('; ') }

    it 'passes values with more than 4,096 commas between them' do
      commas = ',' * 2_100

      expect(request("prefs=#{commas}; theme=#{commas}").first).to eq(200)
    end

    it 'passes more than 4,096 cookies' do
      expect(request(many_cookies).first).to eq(200)
      expect(request("#{many_cookies}; onetime.session=abc").first).to eq(200)
    end

    it 'still refuses a repeated or encoded session cookie after more than 4,096 cookies' do
      expect(request("#{many_cookies}; onetime.session=a; onetime.session=b").first).to eq(403)
      expect(request("onetime.session=a; #{many_cookies}; onetime.session=b").first).to eq(403)
      expect(request("#{many_cookies}; onetime%2Esession=a").first).to eq(403)
    end

    # A web server hands the header over as binary; a test or another
    # server may tag the same bytes UTF-8.
    it 'checks a header with bytes that are not valid UTF-8, under either encoding' do
      passing = "onetime.session=abc; other=\xFF\xFE"
      refused = "other=\xFF\xFE; onetime.session=a; onetime.session=b"

      expect(passing.valid_encoding?).to be(false)
      [passing, passing.b].each { |header| expect(request(header).first).to eq(200) }
      [refused, refused.b].each { |header| expect(request(header).first).to eq(403) }
    end
  end

  describe '#parent_domains' do
    it 'lists every proper suffix with at least two labels, longest first' do
      expect(middleware.parent_domains('a.b.example.com')).to eq(%w[b.example.com example.com])
      expect(middleware.parent_domains('eu.example.com')).to eq(%w[example.com])
    end

    it 'is empty for two-label, single-label, IP-literal and blank hosts' do
      expect(middleware.parent_domains('example.com')).to eq([])
      expect(middleware.parent_domains('localhost')).to eq([])
      expect(middleware.parent_domains('127.0.0.1')).to eq([])
      expect(middleware.parent_domains('[::1]')).to eq([])
      expect(middleware.parent_domains(nil)).to eq([])
    end
  end

  # rack-protection 4.2.1 memoizes bad_cookies on the middleware instance and
  # never clears it, so with the stock class one refused request would refuse
  # every request that followed through the same instance.
  describe 'per-request state' do
    it 'refuses only the request that carries the duplicate' do
      expect(request('onetime.session=a; onetime.session=b').first).to eq(403)
      expect(request('onetime.session=a').first).to eq(200)
      expect(request(nil).first).to eq(200)
      expect(request('onetime.session=a; onetime.session=b').first).to eq(403)
      expect(request('onetime.session=c').first).to eq(200)
    end

    it 'leaves no bad-cookie list on the shared instance' do
      request('onetime.session=a; onetime.session=b')

      expect(middleware.instance_variable_get(:@bad_cookies)).to be_nil
    end
  end
end
