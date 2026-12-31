# spec/integration/full/logout_ends_active_session_spec.rb
#
# frozen_string_literal: true

# Logout must end the session on the server, not only in this response.
#
# The Rack session store is last-writer-wins and every response re-sends the
# session cookie. A request that loaded the session BEFORE a logout and
# commits AFTER it writes the whole blob back under the old id and hands the
# browser the old cookie again. Found by the #4459 browser test "a session
# ended outside the tab": with dashboard fetches in flight during a logout in
# another tab, the next GET /bootstrap/me answered `authenticated`.
#
# Before this change logout only cleared the blob, so the written-back copy
# was a complete, valid session: its active-session row was never removed.
# Logout now removes the row first (Onetime::Session::ActiveSessionGate.end_session),
# which makes the copy refusable like any other revoked session.
#
# The in-flight request is reproduced by its effect: the blob and the cookie
# are put back exactly as they were before the logout.

require 'spec_helper'
require_relative '../../support/customer_session_failure_matrix'

RSpec.describe 'Logout ends the active session (#4451)', type: :integration do
  include_context 'auth_rack_test'
  include CustomerSessionFailureMatrix

  let(:matrix_password) { 'Logout-Test1234!' }

  before do
    @matrix_customer = anonymous_probe_customer
    establish_matrix_session!
  end

  # What a request that loaded the session before the logout holds, and what
  # its commit and its Set-Cookie put back.
  def capture_session
    db  = Familia.dbclient
    key = session_store.find_key(db, current_session_id)
    { sid: current_session_id, key: key, raw: db.get(key), ttl: db.ttl(key) }
  end

  #
  # @param marker [Boolean] false also removes the ended-marker, so that only
  #   the missing active-session row can refuse the copy
  def write_back!(captured, marker: true)
    Familia.dbclient.del(Onetime::Session::Ended.key_for(captured.fetch(:sid))) unless marker
    Familia.dbclient.set(captured.fetch(:key), captured.fetch(:raw), ex: captured.fetch(:ttl))
    clear_cookies
    set_cookie "onetime.session=#{captured.fetch(:sid)}"
  end

  # The two logouts a browser can reach in full mode. POST /auth/logout is
  # Rodauth's (the SPA's sign-out button); its active_sessions feature already
  # removed the row. GET /logout is Web Core's (links, the colonel, a typed
  # URL) and only cleared the blob.
  def sign_out(path)
    path == '/auth/logout' ? post_json(path, {}) : get(path)
    expect(last_response.status).to be_between(200, 302)
  end

  shared_examples 'a logout that a late write cannot undo' do |verb, path|
    it "#{verb.upcase} #{path} removes the active-session row", :aggregate_failures do
      expect(activity_count).to eq(1)

      sign_out(path)

      expect(activity_count).to eq(0)
    end

    it "#{verb.upcase} #{path}: the session written back by an in-flight request is refused", :aggregate_failures do
      captured = capture_session
      expect(request_surface(:bootstrap, request_id: 'before-logout')[:auth_status]).to eq('authenticated')

      sign_out(path)
      write_back!(captured, marker: false)

      # The copy is complete — without the row it would be a valid session.
      expect(session_blob).to include('authenticated' => true, 'external_id' => @matrix_customer.extid)

      polled = request_surface(:bootstrap, request_id: 'after-logout-poll')
      expect(polled[:status]).to eq(200)
      expect(polled[:auth_status]).to eq('anonymous')
      expect(polled[:customer_exposed]).to be(false)
      expect(polled[:snapshot_keys]).to be_empty

      write_back!(captured, marker: false)
      refused = request_surface(:protected_api, request_id: 'after-logout-api')
      expect(refused[:status]).to eq(401)
      expect(refused[:refusal_code]).to eq('active_session_revoked')
    end

    it "#{verb.upcase} #{path}: the ended-marker refuses the copy before it is read", :aggregate_failures do
      captured = capture_session

      sign_out(path)
      write_back!(captured)

      refused = request_surface(:protected_api, request_id: 'after-logout-marked')
      expect(refused[:status]).to eq(401)
      expect(refused[:refusal_code]).to eq('not_authenticated')
      expect(session_store.find_key(Familia.dbclient, captured.fetch(:sid))).to be_nil
    end
  end

  it_behaves_like 'a logout that a late write cannot undo', :get, '/logout'
  it_behaves_like 'a logout that a late write cannot undo', :post, '/auth/logout'

  # A single-session revoke deletes the blob and leaves the active-session
  # row (Operations::Sessions::RevokeForCustomer), so in full mode the row
  # does not cover it: a request in flight would write back a copy the row
  # still vouches for. The ended-marker refuses that write
  # (Onetime::Session::Ended). Driven through a real held request, so the late
  # write is Onetime::Session::RackStore#write_session's own.
  it 'a revoked session is not written back by a request that was in flight', :aggregate_failures do
    sid = current_session_id

    held = hold_request_while do
      Onetime::Operations::Sessions::RevokeForCustomer.new(
        custid: @matrix_customer.extid,
        session_id: sid,
        actor: @matrix_customer,
      ).call
    end

    expect(held.status).to eq(200)
    expect(activity_count).to eq(1)
    expect(session_store.find_key(Familia.dbclient, sid)).to be_nil
    expect(held.headers['set-cookie'].to_s).not_to include(sid)

    clear_cookies
    set_cookie "onetime.session=#{sid}"
    expect(request_surface(:protected_api, request_id: 'after-revoke-api')[:status]).to eq(401)
  end

  # A password change moves the session to a new id. The active-session row
  # does not follow the id, so an end that arrives in between must reach the
  # new id through the marker of the old one.
  describe 'an end that arrives while a password change renews the id' do
    let(:new_password) { 'Renewal-New5678!' }

    def change_password_and_then(sid)
      fired = false
      allow(Onetime::Session::Ended).to receive(:mark).and_wrap_original do |original, id, **kwargs|
        result = original.call(id, **kwargs)
        if !fired && kwargs[:renewal] && id == sid
          fired = true
          Thread.new { yield }.join
        end
        result
      end
      post_json '/auth/change-password',
        { 'password' => matrix_password, 'new-password' => new_password, 'password-confirm' => new_password }
      expect(last_response.status).to eq(200), last_response.body
      expect(fired).to be(true)
    end

    def live_sessions
      db = Familia.dbclient
      session_store.scan_keys(db).select do |key|
        session_store.load_data(db, key, codec: session_codec)&.fetch('external_id', nil) == @matrix_customer.extid
      end
    end

    it 'a logout with the same cookie ends it' do
      sid = current_session_id
      change_password_and_then(sid) do
        other = Rack::Test::Session.new(Rack::MockSession.new(app))
        other.set_cookie "onetime.session=#{sid}"
        other.get '/logout'
      end

      expect(live_sessions).to be_empty
    end

    it 'a revoke of the session ends it' do
      sid = current_session_id
      change_password_and_then(sid) do
        Onetime::Operations::Sessions::RevokeForCustomer.new(
          custid: @matrix_customer.extid, session_id: sid, actor: @matrix_customer,
        ).call
      end

      expect(live_sessions).to be_empty
    end

    it 'keeps the session when nothing ends it' do
      change_password_and_then(current_session_id) { nil }

      expect(live_sessions.size).to eq(1)
    end
  end

  it "leaves the account's other sessions signed in", :aggregate_failures do
    other = SecureRandom.hex(32)
    test_db[:account_active_session_keys].insert(account_id: @matrix_account[:id], session_id: other)

    get '/logout'

    expect(active_session_rows.select_map(:session_id)).to eq([other])
  end
end
