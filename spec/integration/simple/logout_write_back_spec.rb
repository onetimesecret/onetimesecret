# spec/integration/simple/logout_write_back_spec.rb
#
# frozen_string_literal: true

# RISK-2026-09-19-01: a request in flight during a logout must not be able to
# undo it.
#
# The session store is last-writer-wins and every response re-sends the
# session cookie. A request that LOADED the session before it was ended and
# COMMITS after it used to write the whole blob back under the old id and hand
# the browser the old cookie. Full mode refuses that copy through the missing
# active-session row (spec/integration/full/logout_ends_active_session_spec.rb).
# Simple mode has no row: the copy was a complete, valid session.
#
# Unlike the full-mode spec, which puts the blob back by hand, this one runs
# the real thing: one request is held open between its session read and its
# session write while a second one ends the session, so the late write goes
# through Onetime::Session::RackStore#write_session. The second request runs on its own
# thread and is joined before the first continues, which makes the
# interleaving exact rather than timed.

require_relative '../integration_spec_helper'
require_relative '../../support/customer_session_failure_matrix'

RSpec.describe 'A request in flight cannot undo the end of its session (RISK-2026-09-19-01)', type: :integration do
  include_context 'auth_rack_test'
  include CustomerSessionFailureMatrix

  let(:matrix_password) { 'WriteBack-Test1234!' }
  let(:app) do
    @simple_write_back_app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  before(:all) do
    Onetime.boot! :test
  end

  before do
    skip 'requires simple auth mode' unless Onetime.auth_config.simple_enabled?

    @matrix_customer = anonymous_probe_customer
    establish_simple_matrix_session!
  end

  def blob_key_for(sid)
    session_store.find_key(Familia.dbclient, sid)
  end

  # The logout as another tab of the same browser sends it: same cookie, its
  # own Rack::Test session so the held request's cookie jar is untouched.
  def logout_from_another_tab(sid)
    other = Rack::Test::Session.new(Rack::MockSession.new(app))
    other.set_cookie "onetime.session=#{sid}"
    other.get '/logout'
    other.last_response
  end

  # A read of a route that needs a session, with its own cookie jar.
  def account_read_for(sid)
    other = Rack::Test::Session.new(Rack::MockSession.new(app))
    other.set_cookie "onetime.session=#{sid}"
    other.get '/api/account/', {}, { 'HTTP_ACCEPT' => 'application/json' }
    other.last_response
  end

  it 'refuses the late write after GET /logout: no blob, no cookie, and the old id is signed out', :aggregate_failures do
    sid = current_session_id
    expect(request_surface(:bootstrap, request_id: 'write-back-before')[:auth_status]).to eq('authenticated')

    logout_status = nil
    held          = hold_request_while { logout_status = logout_from_another_tab(sid).status }

    # The held request was authenticated when it was decided, and answers so.
    expect(logout_status).to be_between(200, 302)
    expect(held.status).to eq(200)

    # Its write was refused: the blob is gone and the old cookie is not
    # handed back.
    expect(blob_key_for(sid)).to be_nil
    expect(held.headers['set-cookie'].to_s).not_to include(sid)

    # A browser still holding the old cookie is signed out, and is moved off
    # the ended id so its anonymous session can be saved.
    clear_cookies
    set_cookie "onetime.session=#{sid}"
    polled = request_surface(:bootstrap, request_id: 'write-back-after')
    expect(polled).to include(status: 200, auth_status: 'anonymous', authenticated: false)
    expect(current_session_id).not_to eq(sid)
  end

  it 'refuses the late write after a colonel revokes the session', :aggregate_failures do
    sid = current_session_id

    held = hold_request_while do
      Onetime::Operations::Sessions::RevokeForCustomer.new(
        custid: @matrix_customer.extid,
        session_id: sid,
        actor: @matrix_customer,
      ).call
    end

    expect(held.status).to eq(200)
    expect(blob_key_for(sid)).to be_nil

    clear_cookies
    set_cookie "onetime.session=#{sid}"
    expect(request_surface(:protected_api, request_id: 'write-back-revoked')[:status]).to eq(401)
  end

  # The late write exists for a moment, between its SET and the check that takes
  # it back out. A request that reads it in that moment, with a copy of the
  # cookie, must not be signed in.
  it 'does not sign in a request that reads the late write before it is taken back out', :aggregate_failures do
    sid        = current_session_id
    logged_out = false
    observed   = nil

    allow(Onetime::Session::Ended).to receive(:ended?).and_wrap_original do |original, id, **kwargs|
      if logged_out && observed.nil? && blob_key_for(sid)
        observed = :pending
        observed = Thread.new { account_read_for(sid).status }.value
      end
      original.call(id, **kwargs)
    end

    held = hold_request_while do
      logout_from_another_tab(sid)
      logged_out = true
    end

    expect(held.status).to eq(200)
    expect(observed).to eq(401)
    expect(blob_key_for(sid)).to be_nil
  end

  it 'does not sign in a copy that was left under an ended id, and removes it', :aggregate_failures do
    sid = current_session_id
    raw = Familia.dbclient.get(blob_key_for(sid))
    logout_from_another_tab(sid)
    Familia.dbclient.set("session:#{sid}", raw, ex: 600)

    expect(account_read_for(sid).status).to eq(401)
    expect(blob_key_for(sid)).to be_nil
  end

  # A request that keeps the user signed in and asks for a new session id moves
  # the session data to that id. It must not do so for a session that ended
  # while the request was in flight.
  describe 'a request that renews the session id' do
    # Run the block when the next request has read its session and before it
    # goes on.
    def end_session_during_next_request
      fired = false
      allow(Onetime::Session::CustomerSessionEvaluator).to receive(:evaluate).and_wrap_original do |original, session, **kwargs|
        verdict = original.call(session, **kwargs)
        unless fired
          fired = true
          Thread.new { yield }.join
        end
        verdict
      end
    end

    def sessions_of(customer)
      db = Familia.dbclient
      session_store.scan_keys(db).select do |key|
        session_store.load_data(db, key, codec: session_codec)&.fetch('external_id', nil) == customer.extid
      end
    end

    def json_post(path, body, token)
      post path,
        body.merge(shrimp: token).to_json,
        { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json', 'HTTP_X_CSRF_TOKEN' => token }
      last_response
    end

    def change_password(token)
      json_post(
        '/api/account/change-password',
        { 'password' => matrix_password, 'newpassword' => 'Renewal-New5678!', 'password-confirm' => 'Renewal-New5678!' },
        token,
      )
    end

    it 'does not move a session that a logout ended to a new id', :aggregate_failures do
      sid   = current_session_id
      token = fetch_csrf_token
      end_session_during_next_request { logout_from_another_tab(sid) }

      response = change_password(token)

      expect(response.status).to eq(200), response.body
      expect(sessions_of(@matrix_customer)).to be_empty
      expect(response.headers['set-cookie'].to_s).not_to include('onetime.session=')
      expect(account_read_for(sid).status).to eq(401)
    end

    it 'does not move a session that a colonel revoked to a new id' do
      sid   = current_session_id
      token = fetch_csrf_token
      end_session_during_next_request do
        Onetime::Operations::Sessions::RevokeForCustomer.new(
          custid: @matrix_customer.extid,
          session_id: sid,
          actor: @matrix_customer,
        ).call
      end

      change_password(token)

      expect(sessions_of(@matrix_customer)).to be_empty
    end

    # The other order: the renewal has marked the old id, and the end arrives
    # before the new id is written.
    describe 'when the end arrives after the renewal' do
      # Run the block once, right after the old id got its renewal marker.
      def after_renewal_marker(sid)
        fired = false
        allow(Onetime::Session::Ended).to receive(:mark).and_wrap_original do |original, id, **kwargs|
          result = original.call(id, **kwargs)
          if !fired && kwargs[:renewal] && id == sid
            fired = true
            Thread.new { yield }.join
          end
          result
        end
      end

      # Run the block once, right after the old blob was deleted.
      def after_old_blob_deleted(sid)
        fired = false
        allow(Onetime::Session::Sidecar).to receive(:purge).and_wrap_original do |original, id, **kwargs|
          if !fired && id == sid
            fired = true
            Thread.new { yield }.join
          end
          original.call(id, **kwargs)
        end
      end

      def revoke(sid)
        Onetime::Operations::Sessions::RevokeForCustomer.new(
          custid: @matrix_customer.extid, session_id: sid, actor: @matrix_customer,
        ).call
      end

      def revoke_all
        Onetime::Operations::Sessions::RevokeAllForCustomer.new(
          customer: @matrix_customer, actor: @matrix_customer,
        ).call
      end

      {
        'a logout' => ->(example, sid) { example.logout_from_another_tab(sid) },
        'a revoke' => ->(example, sid) { example.revoke(sid) },
        'a revoke of all sessions' => ->(example, _sid) { example.revoke_all },
      }.each do |name, ender|
        %i[after_renewal_marker after_old_blob_deleted].each do |moment|
          it "#{name} #{moment.to_s.tr('_', ' ')} ends a session whose password is changed", :aggregate_failures do
            sid   = current_session_id
            token = fetch_csrf_token
            ended = false
            send(moment, sid) do
              ender.call(self, sid)
              ended = true
            end

            response = change_password(token)

            expect(ended).to be(true)
            expect(response.status).to eq(200), response.body
            expect(sessions_of(@matrix_customer)).to be_empty
            expect(response.headers['set-cookie'].to_s).not_to include('onetime.session=')
          end
        end

        it "#{name} ends a session that a colonel step-up renewed", :aggregate_failures do
          @matrix_customer.role        = 'colonel'
          @matrix_customer.verified_by = 'email'
          @matrix_customer.save
          stub_colonel_elevation(enabled: true, window: 600)
          sid   = current_session_id
          token = fetch_csrf_token
          ended = false
          allow(Onetime::Session::Rotation).to receive(:rotate!).and_wrap_original do |original, *args, **kwargs|
            result = original.call(*args, **kwargs)
            Thread.new { ender.call(self, sid) }.join
            ended = result.complete
            result
          end

          json_post('/api/colonel/elevation', { factor: 'password', password: matrix_password }, token)

          expect(ended).to be(true)
          expect(sessions_of(@matrix_customer)).to be_empty
        end
      end

      # Not an end: another request of the session writes the old blob back
      # while the step-up renews the id.
      it 'keeps a step-up when only a late write arrives', :aggregate_failures do
        @matrix_customer.role        = 'colonel'
        @matrix_customer.verified_by = 'email'
        @matrix_customer.save
        stub_colonel_elevation(enabled: true, window: 600)
        sid   = current_session_id
        token = fetch_csrf_token
        raw   = Familia.dbclient.get(blob_key_for(sid))
        after_old_blob_deleted(sid) { Familia.dbclient.set("session:#{sid}", raw, ex: 600) }

        response = json_post('/api/colonel/elevation', { factor: 'password', password: matrix_password }, token)

        expect(response.status).to eq(200), response.body
        expect(blob_key_for(sid)).to be_nil
        expect(account_read_for(current_session_id).status).to eq(200)
      end

      it 'refuses the step-up, without a write error, when the end arrives before the old session is destroyed', :aggregate_failures do
        @matrix_customer.role        = 'colonel'
        @matrix_customer.verified_by = 'email'
        @matrix_customer.save
        stub_colonel_elevation(enabled: true, window: 600)
        sid   = current_session_id
        token = fetch_csrf_token
        after_renewal_marker(sid) { revoke(sid) }
        errors = []
        allow_any_instance_of(Onetime::Session::RackStore).to receive(:session_logger).and_wrap_original do |original|
          original.call.tap { |logger| allow(logger).to receive(:error) { |message, *| errors << message } }
        end

        response = json_post('/api/colonel/elevation', { factor: 'password', password: matrix_password }, token)

        expect(response.status).not_to eq(200)
        expect(sessions_of(@matrix_customer)).to be_empty
        expect(errors).to be_empty
      end

      it 'keeps the renewed session, and only its new id in the index, when nothing ends it', :aggregate_failures do
        sid = current_session_id

        expect(change_password(fetch_csrf_token).status).to eq(200)

        expect(current_session_id).not_to eq(sid)
        expect(account_read_for(current_session_id).status).to eq(200)
        expect(@matrix_customer.active_sessions.revrange(0, -1)).to eq([current_session_id])
      end
    end

    it 'refuses a colonel step-up on a session that a logout ended', :aggregate_failures do
      @matrix_customer.role        = 'colonel'
      @matrix_customer.verified_by = 'email'
      @matrix_customer.save
      stub_colonel_elevation(enabled: true, window: 600)
      sid   = current_session_id
      token = fetch_csrf_token
      end_session_during_next_request { logout_from_another_tab(sid) }

      response = json_post('/api/colonel/elevation', { factor: 'password', password: matrix_password }, token)

      expect(response.status).not_to eq(200), response.body
      expect(sessions_of(@matrix_customer)).to be_empty
    end

    it 'answers the second of two logouts with a session that can sign in', :aggregate_failures do
      sid = current_session_id
      end_session_during_next_request { logout_from_another_tab(sid) }

      get '/logout'

      expect(last_response.status).to be_between(200, 302)
      expect(current_session_id).not_to eq(sid)
      expect(sessions_of(@matrix_customer)).to be_empty

      login = json_post('/auth/login', { login: @matrix_customer.email, password: matrix_password }, fetch_csrf_token)
      expect(login.status).to eq(200), login.body
    end

    it 'signs in although the anonymous session of the request ended', :aggregate_failures do
      get '/logout'
      token   = fetch_csrf_token
      sid     = current_session_id
      ended   = false
      allow(Onetime::Session::Rotation).to receive(:rotate!).and_wrap_original do |original, *args, **kwargs|
        Onetime::Session::Ended.mark(sid)
        ended = true
        original.call(*args, **kwargs)
      end

      login = json_post('/auth/login', { login: @matrix_customer.email, password: matrix_password }, token)

      expect(ended).to be(true)
      expect(login.status).to eq(200), login.body
      expect(account_read_for(current_session_id).status).to eq(200)
    end
  end

  it 'keeps no copy of the session id in the marker', :aggregate_failures do
    sid = current_session_id
    logout_from_another_tab(sid)

    key = Onetime::Session::Ended.key_for(sid)
    expect(Familia.dbclient.exists?(key)).to be(true)
    expect(key).not_to include(sid)
    expect(key).not_to include('session')
    expect(Familia.dbclient.ttl(key)).to be_between(1, Onetime::Session::Ended::TTL)
    expect(Familia.dbclient.get(key)).to eq('1')
  end

  it 'does not disturb an ordinary request: the session is written and stays signed in' do
    expect(request_surface(:protected_api, request_id: 'write-back-ordinary')[:status]).to eq(200)
    expect(session_blob).to include('authenticated' => true)
  end
end
