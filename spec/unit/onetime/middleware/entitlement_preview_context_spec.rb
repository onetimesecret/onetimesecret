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

  before do
    allow(Onetime::Customer).to receive(:find_by_extid).with('ur_colonel').and_return(colonel)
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

        expect(OT).to have_received(:info).with(/\[entitlement_preview\] preview ended/, extid: 'ur_former')
      end

      it 'deletes the session-scoped sets the keys name' do
        dbclient = instance_double(Redis, del: 2)
        allow(Familia).to receive(:dbclient).and_return(dbclient)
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
