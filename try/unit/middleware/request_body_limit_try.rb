# try/unit/middleware/request_body_limit_try.rb
#
# frozen_string_literal: true

# Tests for Onetime::Middleware::RequestBodyLimit: a request whose body
# exceeds the configured ceiling is refused with 413 before any parser
# buffers it, while a body within the ceiling passes through. A request
# that omits Content-Length (chunked) has its body bounded by a read and
# handed on as a rewound StringIO so a later parser still reads it whole.

require 'stringio'

require_relative '../../support/test_helpers'

OT.boot! :test, false

require_relative '../../../lib/onetime/middleware/request_body_limit'

CAP = 1000

# Records the body the downstream app saw, so the pass-through paths can
# assert the parser still reads the full body.
@seen = {}
@app  = ->(env) { @seen[:body] = env['rack.input'] ? env['rack.input'].read : nil; [200, {}, ['ok']] }
@mw   = Onetime::Middleware::RequestBodyLimit.new(@app, max_bytes: CAP)

# :auto sets Content-Length to the body size; :none omits it (chunked-like);
# any string sets it verbatim.
@env_for = lambda do |method, body, content_length = :auto|
  env = { 'REQUEST_METHOD' => method, 'rack.input' => StringIO.new(body) }
  env['CONTENT_LENGTH'] = (content_length == :auto ? body.bytesize.to_s : content_length) unless content_length == :none
  env
end

# =================================================================
# RequestBodyLimit
# =================================================================

## A declared Content-Length over the ceiling is refused with 413, app untouched
@seen[:body] = :untouched
status, = @mw.call(@env_for.call('POST', 'x' * 2000))
[status, @seen[:body]]
#=> [413, :untouched]

## A body within the ceiling passes through and the parser reads it whole
@seen[:body] = nil
status, = @mw.call(@env_for.call('POST', 'y' * 500))
[status, @seen[:body]]
#=> [200, ('y' * 500)]

## A body within the ceiling leaves rack.input as the same object
@env = @env_for.call('POST', 'y' * 500)
@original = @env['rack.input']
@mw.call(@env)
@env['rack.input'].equal?(@original)
#=> true

## No Content-Length, body over the ceiling, is refused with 413
@seen[:body] = :untouched
status, = @mw.call(@env_for.call('POST', 'z' * 2000, :none))
[status, @seen[:body]]
#=> [413, :untouched]

## No Content-Length, body within the ceiling, passes with the whole body readable
@seen[:body] = nil
status, = @mw.call(@env_for.call('POST', 'w' * 500, :none))
[status, @seen[:body]]
#=> [200, ('w' * 500)]

## A blank Content-Length is treated as absent and the oversized body is refused
@seen[:body] = :untouched
status, = @mw.call(@env_for.call('POST', 'q' * 2000, ''))
[status, @seen[:body]]
#=> [413, :untouched]

## A GET with no body passes through
status, = @mw.call(@env_for.call('GET', '', :none))
status
#=> 200

## An already-emptied body (Content-Length 0) passes through, same object
@env = { 'REQUEST_METHOD' => 'POST', 'CONTENT_LENGTH' => '0', 'rack.input' => StringIO.new('') }
@original = @env['rack.input']
status, = @mw.call(@env)
[status, @env['rack.input'].equal?(@original)]
#=> [200, true]

## A non-positive ceiling disables the guard
@disabled = Onetime::Middleware::RequestBodyLimit.new(@app, max_bytes: 0)
status, = @disabled.call(@env_for.call('POST', 'h' * 50_000))
status
#=> 200

## A body exactly at the ceiling is allowed
@seen[:body] = nil
status, = @mw.call(@env_for.call('POST', 'e' * CAP))
[status, @seen[:body]]
#=> [200, ('e' * CAP)]

## A DELETE with a declared oversized body is refused with 413 (some clients send a JSON DELETE)
@seen[:body] = :untouched
status, = @mw.call(@env_for.call('DELETE', 'd' * 2000))
[status, @seen[:body]]
#=> [413, :untouched]

## A DELETE with no Content-Length and an oversized body is refused with 413
@seen[:body] = :untouched
status, = @mw.call(@env_for.call('DELETE', 'd' * 2000, :none))
[status, @seen[:body]]
#=> [413, :untouched]

# =================================================================
# RequestBodyLimit.resolve_max_bytes
# =================================================================

## An unset ceiling derives the default from the secret size, floored at 4 MiB
Onetime::Middleware::RequestBodyLimit.resolve_max_bytes(nil, 10_000)
#=> 4_194_304

## A large secret size raises the default with x6 headroom for JSON escapes
Onetime::Middleware::RequestBodyLimit.resolve_max_bytes(nil, 2_000_000)
#=> (2_000_000 * 6) + 65_536

## An integer ceiling is used as given
Onetime::Middleware::RequestBodyLimit.resolve_max_bytes(1_048_576, 10_000)
#=> 1_048_576

## An integer string ceiling is parsed to its byte count
Onetime::Middleware::RequestBodyLimit.resolve_max_bytes('1048576', 10_000)
#=> 1_048_576

## A non-numeric ceiling is ignored and the derived default is used
Onetime::Middleware::RequestBodyLimit.resolve_max_bytes('4MiB', 10_000)
#=> 4_194_304

## A zero ceiling is kept as given, so #call disables the guard
Onetime::Middleware::RequestBodyLimit.resolve_max_bytes(0, 10_000)
#=> 0

## A negative ceiling is kept as given, so #call disables the guard
Onetime::Middleware::RequestBodyLimit.resolve_max_bytes(-1, 10_000)
#=> -1
