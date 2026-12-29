# spec/unit/onetime/middleware/entitlement_preview_context_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/middleware/entitlement_preview_context'

# Unit tests for the entitlement preview context middleware (ADR-020).
#
# The middleware copies the session's preview keys into the Fiber-local
# consulted by the entitlement/limit chokepoints, and clears it in ensure.
# Correctness of the clear is what prevents preview state from bleeding
# across requests on the same fiber.
#
# A preview is a colonel tool: the keys apply only while the session's
# account is a mailbox-verified colonel, read on each request that carries
# a key.
RSpec.describe Onetime::Middleware::EntitlementPreviewContext do
  let(:observed) { {} }

  let(:downstream) do
    lambda do |_env|
      observed[:context] = Onetime::EntitlementPreview.context
      [200, { 'content-type' => 'application/json' }, ['{}']]
    end
  end

  let(:middleware) { described_class.new(downstream) }

  let(:colonel) { account(colonel: true, mailbox_verified: true) }

  def account(colonel:, mailbox_verified:)
    customer = instance_double(Onetime::Customer, mailbox_verified?: mailbox_verified)
    allow(customer).to receive(:role?).with('colonel').and_return(colonel)
    customer
  end

  def env_with_session(session)
    { 'rack.session' => session }
  end

  # A session of the account stored under +extid+, with the given preview
  # keys. The account id is a String key and the preview keys are Symbols,
  # as the code that writes each of them spells it.
  def session_of(extid, **preview_keys)
    { 'external_id' => extid }.merge(preview_keys)
  end

  def colonel_session(**preview_keys)
    session_of('ur_colonel', **preview_keys)
  end

  def stub_account(extid, account)
    allow(Onetime::Customer).to receive(:find_by_extid).with(extid).and_return(account)
  end

  # The datastore client of the end path: DEL for the override sets, and
  # SET NX for the one-time claim on the end event, which it grants.
  let(:dbclient) { instance_double(Redis, del: 2, set: true) }

  before do
    stub_account('ur_colonel', colonel)
    allow(Familia).to receive(:dbclient).and_return(dbclient)
    allow(Onetime::ColonelAuditEvent).to receive(:record)
    allow(Onetime::ColonelAuditEvent).to receive(:record_security)
  end

  after { Onetime::EntitlementPreview.clear }

  describe 'context population' do
    it 'stashes the session preview keys for the duration of the request' do
      env = env_with_session(
        colonel_session(
          entitlement_preview_planid: 'identity_v1',
          entitlement_preview_grants_key: 'session:abc:entitlement_preview_grants',
          entitlement_preview_revokes_key: 'session:abc:entitlement_preview_revokes',
        ),
      )

      status, = middleware.call(env)

      expect(status).to eq(200)
      expect(observed[:context]).to eq(
        planid: 'identity_v1',
        grants_key: 'session:abc:entitlement_preview_grants',
        revokes_key: 'session:abc:entitlement_preview_revokes',
      )
    end

    it 'stashes a planid-only context when the session lacks reconciliation keys' do
      env = env_with_session(colonel_session(entitlement_preview_planid: 'identity_v1'))

      middleware.call(env)

      expect(observed[:context]).to eq(planid: 'identity_v1', grants_key: nil, revokes_key: nil)
    end

    it 'sets no context when the session has no preview keys' do
      middleware.call(env_with_session({}))

      expect(observed[:context]).to be_nil
    end

    it 'sets no context when the preview keys are empty strings' do
      env = env_with_session(
        colonel_session(
          entitlement_preview_planid: '',
          entitlement_preview_grants_key: '',
          entitlement_preview_revokes_key: '',
        ),
      )

      middleware.call(env)

      expect(observed[:context]).to be_nil
    end

    it 'sets no context on a sessionless env' do
      middleware.call({})

      expect(observed[:context]).to be_nil
    end
  end

  describe 'colonel check' do
    let(:preview_keys) { { entitlement_preview_planid: 'identity_v1' } }

    it 'leaves the session of a sitting colonel unchanged' do
      session = colonel_session(**preview_keys)

      middleware.call(env_with_session(session))

      expect(observed[:context]).to include(planid: 'identity_v1')
      expect(session).to eq(colonel_session(**preview_keys))
    end

    it 'applies no preview, and keeps the keys, where the system roles are not in force' do
      session = colonel_session(**preview_keys)

      Onetime::AdminReach.without_system_roles(:network_not_allowed) { middleware.call(env_with_session(session)) }

      expect(observed[:context]).to be_nil
      expect(session).to eq(colonel_session(**preview_keys))
    end

    it 'does not load the account when the session has no preview keys' do
      middleware.call(env_with_session(colonel_session))

      expect(Onetime::Customer).not_to have_received(:find_by_extid)
    end

    it 'does not load the account when the preview keys are empty strings' do
      middleware.call(env_with_session(colonel_session(entitlement_preview_planid: '')))

      expect(Onetime::Customer).not_to have_received(:find_by_extid)
    end

    context 'when the account is not a colonel any more' do
      let(:session) { session_of('ur_former', **preview_keys) }

      before do
        former = account(colonel: false, mailbox_verified: true)
        allow(Onetime::Customer).to receive(:find_by_extid).with('ur_former').and_return(former)
      end

      it 'sets no context and serves the request' do
        status, = middleware.call(env_with_session(session))

        expect(status).to eq(200)
        expect(observed).to eq(context: nil)
      end

      it 'removes the preview keys from the session' do
        middleware.call(env_with_session(session))

        expect(session).to eq('external_id' => 'ur_former')
      end

      it 'logs the end of the preview' do
        allow(OT).to receive(:info)

        middleware.call(env_with_session(session))

        expect(OT).to have_received(:info)
          .with(/\[entitlement_preview\] preview ended/, extid: 'ur_former', ended_by: 'role_removed')
      end

      it 'deletes the session-scoped sets the keys name' do
        session.merge!(
          entitlement_preview_grants_key: 'session:abc:entitlement_preview_grants',
          entitlement_preview_revokes_key: 'session:abc:entitlement_preview_revokes',
        )

        middleware.call(env_with_session(session))

        expect(dbclient).to have_received(:del).with(
          'session:abc:entitlement_preview_grants',
          'session:abc:entitlement_preview_revokes',
        )
        expect(session).to eq('external_id' => 'ur_former')
      end
    end

    it 'sets no context for a colonel whose mailbox is not verified' do
      unverified = account(colonel: true, mailbox_verified: false)
      allow(Onetime::Customer).to receive(:find_by_extid).with('ur_unverified').and_return(unverified)

      middleware.call(env_with_session(session_of('ur_unverified', **preview_keys)))

      expect(observed).to eq(context: nil)
    end

    it 'sets no context when the account does not exist' do
      allow(Onetime::Customer).to receive(:find_by_extid).with('ur_gone').and_return(nil)

      middleware.call(env_with_session(session_of('ur_gone', **preview_keys)))

      expect(observed).to eq(context: nil)
    end

    it 'sets no context when the session names no account' do
      middleware.call(env_with_session(preview_keys.dup))

      expect(observed).to eq(context: nil)
      expect(Onetime::Customer).not_to have_received(:find_by_extid)
    end

    context 'when the account cannot be loaded' do
      let(:session) { session_of('ur_unreadable', **preview_keys) }

      before do
        allow(Onetime::Customer).to receive(:find_by_extid)
          .with('ur_unreadable').and_raise(Redis::CannotConnectError, 'datastore down')
        allow(OT).to receive(:le)
      end

      it 'sets no context and serves the request' do
        status, = middleware.call(env_with_session(session))

        expect(status).to eq(200)
        expect(observed).to eq(context: nil)
      end

      it 'keeps the preview keys, as the role is not known' do
        middleware.call(env_with_session(session))

        expect(session).to eq(session_of('ur_unreadable', **preview_keys))
      end

      it 'logs the failure' do
        middleware.call(env_with_session(session))

        expect(OT).to have_received(:le).with(/\[entitlement_preview\].*Redis::CannotConnectError/)
      end
    end
  end

  # The middleware ends a preview when the session's account is not a
  # mailbox-verified colonel. Each ended preview gives one event in the
  # security trail of the colonel audit log, and none in the operator trail:
  # the request comes from an account that is not an operator. Operators read
  # the verb and the reasons, so the examples give them as literals.
  describe 'audit event for an ended preview' do
    let(:preview_keys) do
      {
        entitlement_preview_planid: 'identity_v1',
        entitlement_preview_grants_key: 'session:abc:entitlement_preview_grants',
        entitlement_preview_revokes_key: 'session:abc:entitlement_preview_revokes',
      }
    end

    def end_event(extid, ended_by, planid: 'identity_v1')
      {
        actor: extid,
        verb: 'entitlement_preview.end',
        target: extid,
        result: :success,
        detail: { planid: planid, ended_by: ended_by },
      }
    end

    def expect_no_audit_event
      expect(Onetime::ColonelAuditEvent).not_to have_received(:record_security)
      expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
    end

    context 'when the account does not have the colonel role' do
      let(:session) { session_of('ur_former', **preview_keys) }

      before { stub_account('ur_former', account(colonel: false, mailbox_verified: true)) }

      it 'records one event with the account, the plan and the reason' do
        middleware.call(env_with_session(session))

        expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once
          .with(**end_event('ur_former', 'role_removed'))
        expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
      end

      it 'records the event after the preview keys are gone from the session' do
        keys_at_record = nil
        allow(Onetime::ColonelAuditEvent).to receive(:record_security) { keys_at_record = session.keys }

        middleware.call(env_with_session(session))

        expect(keys_at_record).to eq(['external_id'])
      end

      it 'records nothing on the next request of the session' do
        2.times { middleware.call(env_with_session(session)) }

        expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once
      end

      # Requests that are in flight together each load the stored session
      # before one of them saves it, so each has a copy with the preview keys.
      # The datastore grants the claim on the end event one time.
      context 'when two requests of the session have the preview keys' do
        let(:claim_keys) { [] }

        before do
          allow(dbclient).to receive(:set) do |key, *|
            claim_keys << key
            claim_keys.size == 1
          end
        end

        it 'records one event' do
          2.times { middleware.call(env_with_session(session.dup)) }

          expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once
            .with(**end_event('ur_former', 'role_removed'))
        end

        it 'makes the same atomic claim in each request' do
          2.times { middleware.call(env_with_session(session.dup)) }

          expect(claim_keys.uniq.size).to eq(1)
          expect(dbclient).to have_received(:set).twice
            .with(/\Aentitlement_preview:end:\h{64}\z/, '1', nx: true, ex: 60)
        end

        it 'keeps the session id out of the name of the claim' do
          middleware.call(env_with_session(session.dup))

          expect(claim_keys.first).not_to include('abc')
        end

        it 'makes another claim for another session of the account' do
          other = session.merge(
            entitlement_preview_grants_key: 'session:xyz:entitlement_preview_grants',
            entitlement_preview_revokes_key: 'session:xyz:entitlement_preview_revokes',
          )

          [session.dup, other].each { |one| middleware.call(env_with_session(one)) }

          expect(claim_keys.uniq.size).to eq(2)
        end
      end

      # Only a refused claim stops the event. An audit event is not lost
      # because the claim cannot be made.
      it 'records the event when the claim raises' do
        allow(dbclient).to receive(:set).and_raise(Redis::CannotConnectError, 'datastore down')
        allow(OT).to receive(:le)

        status, = middleware.call(env_with_session(session))

        expect(status).to eq(200)
        expect(session).to eq('external_id' => 'ur_former')
        expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once
          .with(**end_event('ur_former', 'role_removed'))
        expect(OT).to have_received(:le).with(/\[entitlement_preview\] end claim failed.*Redis::CannotConnectError/)
      end

      it 'serves the request and ends the preview when the audit write raises' do
        allow(Onetime::ColonelAuditEvent).to receive(:record_security).and_raise(Redis::CannotConnectError, 'datastore down')
        allow(OT).to receive(:le)

        status, = middleware.call(env_with_session(session))

        expect(status).to eq(200)
        expect(observed).to eq(context: nil)
        expect(session).to eq('external_id' => 'ur_former')
        expect(OT).to have_received(:le).with(/\[entitlement_preview\] end audit failed: Redis::CannotConnectError/)
      end

      it 'records no plan for a preview that has only the override sets' do
        session.delete(:entitlement_preview_planid)

        middleware.call(env_with_session(session))

        expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once
          .with(**end_event('ur_former', 'role_removed', planid: nil))
      end

      # Such a session has the preview keys on each request. An event for
      # each of them would fill the trail.
      it 'records nothing when the session cannot remove its preview keys' do
        read_only = Class.new do
          def initialize(data) = @data = data
          def [](key)          = @data[key]
        end.new(session)
        allow(OT).to receive(:le)

        2.times { middleware.call(env_with_session(read_only)) }

        expect(observed).to eq(context: nil)
        expect_no_audit_event
        expect(dbclient).not_to have_received(:set)
        expect(OT).to have_received(:le).twice
          .with(/\[entitlement_preview\] preview keys stay in the session/, extid: 'ur_former')
      end

      # A probe path does not save the session (Onetime::Middleware::SessionSkip).
      # The stored session keeps its preview keys, so each such request starts
      # from a copy that has them.
      context 'when the request does not save the session' do
        def unsaved_env
          { 'rack.session' => session.dup, 'rack.session.options' => { skip: true } }
        end

        it 'records nothing, and does not apply the preview' do
          allow(OT).to receive(:info)

          2.times { middleware.call(unsaved_env) }

          expect(observed).to eq(context: nil)
          expect_no_audit_event
          expect(dbclient).not_to have_received(:set)
          expect(OT).to have_received(:info).twice.with(
            /\[entitlement_preview\] preview not applied: .* does not save the session/,
            extid: 'ur_former',
            ended_by: 'role_removed',
          )
        end

        it 'records one event on the request that saves the session' do
          2.times { middleware.call(unsaved_env) }

          middleware.call(env_with_session(session).merge('rack.session.options' => {}))

          expect(session).to eq('external_id' => 'ur_former')
          expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once
            .with(**end_event('ur_former', 'role_removed'))
        end
      end
    end

    it 'gives the reason for a colonel whose mailbox is not verified' do
      stub_account('ur_unverified', account(colonel: true, mailbox_verified: false))
      session = session_of('ur_unverified', **preview_keys)

      middleware.call(env_with_session(session))

      expect(session).to eq('external_id' => 'ur_unverified')
      expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once
        .with(**end_event('ur_unverified', 'mailbox_unverified'))
    end

    it 'gives the reason for an account that does not exist' do
      stub_account('ur_gone', nil)
      session = session_of('ur_gone', **preview_keys)

      middleware.call(env_with_session(session))

      expect(session).to eq('external_id' => 'ur_gone')
      expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once.with(**end_event('ur_gone', 'account_missing'))
    end

    # No account, so no actor and no target. The only identifier would be
    # that of the session, which an event must not carry. The log line stays.
    it 'ends the preview of a session with no account, with a log line and no event' do
      session = preview_keys.dup
      allow(OT).to receive(:info)

      middleware.call(env_with_session(session))

      expect(session).to be_empty
      expect_no_audit_event
      expect(dbclient).not_to have_received(:set)
      expect(OT).to have_received(:info)
        .with(/\[entitlement_preview\] preview ended/, extid: '', ended_by: 'no_account')
    end

    it 'records nothing for a sitting colonel' do
      middleware.call(env_with_session(colonel_session(**preview_keys)))

      expect(observed[:context]).to include(planid: 'identity_v1')
      expect_no_audit_event
    end

    it 'records nothing, and keeps the keys, where the system roles are not in force' do
      stub_account('ur_former', account(colonel: false, mailbox_verified: true))
      session = session_of('ur_former', **preview_keys)

      Onetime::AdminReach.without_system_roles(:network_not_allowed) { middleware.call(env_with_session(session)) }

      expect(session).to eq(session_of('ur_former', **preview_keys))
      expect_no_audit_event
      expect(Onetime::Customer).not_to have_received(:find_by_extid)
    end

    it 'records nothing, and keeps the keys, when the account cannot be loaded' do
      allow(Onetime::Customer).to receive(:find_by_extid)
        .with('ur_unreadable').and_raise(Redis::CannotConnectError, 'datastore down')
      allow(OT).to receive(:le)
      session = session_of('ur_unreadable', **preview_keys)

      status, = middleware.call(env_with_session(session))

      expect(status).to eq(200)
      expect(session).to eq(session_of('ur_unreadable', **preview_keys))
      expect_no_audit_event
    end

    it 'records nothing, and reads no datastore, on a request with no preview key' do
      stub_account('ur_former', account(colonel: false, mailbox_verified: true))

      middleware.call(env_with_session(session_of('ur_former')))

      expect_no_audit_event
      expect(Onetime::Customer).not_to have_received(:find_by_extid)
      expect(Familia).not_to have_received(:dbclient)
    end
  end

  describe 'clearing discipline' do
    it 'clears the Fiber-local after the request completes' do
      env = env_with_session(colonel_session(entitlement_preview_planid: 'identity_v1'))

      middleware.call(env)

      expect(Onetime::EntitlementPreview.context).to be_nil
    end

    it 'clears the Fiber-local even when the app raises' do
      raising_app        = ->(_env) { raise 'boom' }
      raising_middleware = described_class.new(raising_app)
      env                = env_with_session(colonel_session(entitlement_preview_planid: 'identity_v1'))

      expect { raising_middleware.call(env) }.to raise_error('boom')
      expect(Onetime::EntitlementPreview.context).to be_nil
    end

    it 'clears the Fiber-local after a request whose preview was not applied' do
      allow(Onetime::Customer).to receive(:find_by_extid).with('ur_gone').and_return(nil)

      middleware.call(env_with_session(session_of('ur_gone', entitlement_preview_planid: 'identity_v1')))

      expect(Onetime::EntitlementPreview.context).to be_nil
    end

    it 'clears state leaked by a previous request before running the app' do
      Onetime::EntitlementPreview.set(planid: 'leaked_plan', grants_key: nil, revokes_key: nil)

      middleware.call({})

      expect(observed[:context]).to be_nil
    end

    it 'does not apply state leaked by a previous request when the preview is refused' do
      Onetime::EntitlementPreview.set(planid: 'leaked_plan', grants_key: nil, revokes_key: nil)
      allow(Onetime::Customer).to receive(:find_by_extid).with('ur_gone').and_return(nil)

      middleware.call(env_with_session(session_of('ur_gone', entitlement_preview_planid: 'identity_v1')))

      expect(observed).to eq(context: nil)
    end

    it 'replaces leaked state with the current session state' do
      Onetime::EntitlementPreview.set(planid: 'leaked_plan', grants_key: nil, revokes_key: nil)
      env = env_with_session(colonel_session(entitlement_preview_planid: 'identity_v1'))

      middleware.call(env)

      expect(observed[:context][:planid]).to eq('identity_v1')
    end
  end
end
