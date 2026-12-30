# apps/api/v2/spec/logic/secrets/show_secret_spec.rb
#
# frozen_string_literal: true

require_relative '../../../application'
require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require_relative '../../support/actor_attribution_helpers'
require 'onetime/security/request_context'

# Security regression coverage for the double-reveal race (ShowSecret variant).
#
# ShowSecret#process reveals via its private reveal_secret/verify_owner helpers,
# both of which return the value of Secret#revealed!. The gate must withhold the
# plaintext whenever that atomic claim was lost to a concurrent reveal.
#
# See reveal_secret_spec.rb for the sibling RevealSecret coverage; the gate is
# duplicated per controller by design (v1 legacy and each v2 endpoint own their
# own copy rather than sharing a base implementation).
RSpec.describe V2::Logic::Secrets::ShowSecret, type: :integration do
  include ActorAttributionSpecHelpers

  before(:all) do
    require 'onetime'
    Onetime.boot! :test
  end

  def mock_session(entries = {})
    store = entries.dup
    session = double('Session')
    allow(session).to receive(:[]) { |k| store[k] }
    allow(session).to receive(:[]=) { |k, v| store[k] = v }
    allow(session).to receive(:empty?) { store.empty? }
    allow(session).to receive(:clear) { store.clear }
    session
  end

  # Without customer: the caller is anonymous and the user is nil, which is
  # what NoAuthStrategy returns on the auth=noauth guest routes (#2733). The
  # same anonymous Customer double in reveal_secret_spec.rb hid #4831.
  # customer: sets who is logged in for the branches that depend on it. Pass
  # params as a braced hash -- the customer: kwarg would otherwise swallow a
  # bare trailing hash.
  # ip:/user_agent: model the request context the auth strategy resolves into
  # StrategyResult metadata (already edge-masked by Otto in production); nil by
  # default so pre-existing examples run the no-network-context path unchanged.
  def build_logic(params, customer: nil, ip: nil, user_agent: nil, session: mock_session)
    org = double('Organization', objid: "org_#{SecureRandom.hex(4)}")
    allow(org).to receive(:can?).and_return(true)

    metadata = { organization: org }
    metadata[:ip] = ip if ip
    metadata[:user_agent] = user_agent if user_agent

    strategy_result = double('StrategyResult',
      session: session,
      user: customer,
      metadata: metadata,
      auth_method: customer ? 'basicauth' : 'noauth')

    described_class.new(strategy_result, params)
  end

  # Mark a spawned secret as a verification secret the way production does it
  # post-creation (lib/onetime/logic/base.rb send_verification_email,
  # apps/api/account/logic/account/request_email_change.rb:119-126). Partial
  # write on purpose -- save_fields HSETs only :verification and never
  # re-serializes the already-persisted ciphertext (house convention, cf.
  # lib/onetime/models/features/passphrase_hashing.rb:23-26). Must run BEFORE
  # build_logic: process_params fires in the Base constructor and loads its
  # own instance from Redis.
  def flag_as_verification!(secret)
    secret.verification = 'true'
    secret.save_fields(:verification)
  end

  # Record the address the link was emailed to, as send_verification_email
  # does (Secret#delivered_to?). Without it the secret is a link minted before
  # the digest was written. Same partial write and ordering as
  # flag_as_verification!.
  def record_delivery!(secret, address)
    secret.delivery_digest = Onetime::Secret.delivery_digest_for(address)
    secret.save_fields(:delivery_digest)
  end

  let!(:pair)   { Onetime::Receipt.spawn_pair(nil, 3600, 'a secret value') }
  let(:receipt) { pair.first }
  let(:secret)  { pair.last }

  context 'when this request wins the reveal (the normal case)' do
    it 'returns the decrypted plaintext' do
      logic = build_logic({ 'identifier' => secret.identifier, 'continue' => 'true' })
      logic.process_params
      logic.process

      expect(logic.show_secret).to be true
      expect(logic.secret_value).to eq('a secret value')
      expect(logic.success_data[:record][:secret_value]).to eq('a secret value')
    end
  end

  # Safe-method pin (#3633): a metadata fetch (GET without continue) must not
  # advance the secret's lifecycle state. The old previewed! side effect is
  # replaced by append-only telemetry on the receipt's access timeline.
  context 'when fetching metadata without continue' do
    it 'leaves the lifecycle state untouched and records the access on the receipt' do
      logic = build_logic({ 'identifier' => secret.identifier })
      logic.process_params
      logic.process

      expect(logic.show_secret).to be false

      reloaded = Onetime::Secret.load(secret.identifier)
      expect(reloaded.state).to eq('new')
      expect(reloaded.viewable?).to be true

      timeline = Onetime::Receipt.load(receipt.identifier)
      expect(timeline.access_count).to eq(1)
      expect(timeline.access_events.last).to start_with('secret_get:')
    end

    it "records the distinct 'previewed' kind when the creator opens their own link" do
      owner = Onetime::Customer.create!(email: "show-owner-#{SecureRandom.hex(6)}@example.com")
      owner_pair = Onetime::Receipt.spawn_pair(owner.objid, 3600, 'a secret value')
      as_owner = double('Customer', custid: owner.custid, objid: owner.objid, anonymous?: false)

      logic = build_logic({ 'identifier' => owner_pair.last.identifier }, customer: as_owner)
      logic.process_params
      logic.process

      # The creator opening their OWN secret link is the "previewed" event
      # (#3633) -- a distinct, non-mutating signal from a third party's
      # 'secret_get'. It is telemetry only: the secret's state is untouched.
      timeline = Onetime::Receipt.load(owner_pair.first.identifier)
      expect(timeline.access_events.last).to start_with('previewed:')
      expect(Onetime::Secret.load(owner_pair.last.identifier).state).to eq('new')
    end

    it 'records the fetch actor explicitly: creator with the full objid (#3637)' do
      owner = Onetime::Customer.create!(email: "show-fetch-actor-#{SecureRandom.hex(6)}@example.com")
      owner_pair = Onetime::Receipt.spawn_pair(owner.objid, 3600, 'a secret value')
      org = link_receipt_to_org!(owner_pair.first)
      as_owner = double('Customer', custid: owner.custid, objid: owner.objid, anonymous?: false)

      logic = build_logic({ 'identifier' => owner_pair.last.identifier }, customer: as_owner)
      logic.process_params
      logic.process

      # The kind rename ('previewed') is presentation; the actor is recorded
      # explicitly so the trail's consumer never infers it from the kind.
      event = org.secret_activity_events_page.first
      expect(event['kind']).to eq('previewed')
      expect(event['actor']).to eq('creator')
      expect(event['actor_id']).to eq(owner.objid)
    end
  end

  # End-to-end network context capture (#3640, ADR-022): a metadata fetch
  # (GET without continue) reads the request IP/UA from StrategyResult metadata,
  # reduces them to the privacy-safe representation, and threads them through
  # the receipt to the org trail. A winning reveal is deliberately NOT covered
  # here: that access is captured as the `revealed` lifecycle event, not as a
  # `secret_get` (see ShowSecret#process), so it never reaches this path.
  context 'network context capture (metadata fetch)' do
    let(:trail_org) do
      Onetime::Organization.new(
        display_name: 'Show Trail Org',
        contact_email: "show-trail-#{SecureRandom.hex(6)}@example.com",
      ).tap(&:save)
    end

    let!(:pair) { Onetime::Receipt.spawn_pair(nil, 3600, 'a secret value') }

    before do
      receipt.org_id = trail_org.objid
      receipt.save_fields(:org_id)
    end

    it 'records the masked partial IP, partial UA, and keyed hash on the fetch' do
      logic = build_logic(
        { 'identifier' => secret.identifier },
        ip: '203.0.113.42',
        user_agent: 'Mozilla/5.0 (X11; Linux x86_64) Chrome/119.0.0.0 Safari/537.36',
      )
      logic.process_params
      logic.process

      event = Onetime::Organization.load(trail_org.objid).secret_activity_events_page.first
      expect(event['kind']).to eq('secret_get')
      expect(event['net_ip_partial']).to eq('203.0.113.0')
      expect(event['net_ip_hash']).to match(/\A[0-9a-f]{64}\z/)
      expect(event['net_ua_partial']).to include('Chrome')
      expect(event['net_ua_partial']).not_to include('119.0.0.0')
      # Fetch events also carry an explicit actor (#3637): anonymous caller,
      # so no actor_id rides along with the network context.
      expect(event['actor']).to eq('anonymous')
      expect(event).not_to have_key('actor_id')
    end

    # THE NO-REGRESSION GUARD at the endpoint boundary.
    it 'never persists the raw IP or full UA sent by the caller' do
      raw_ip  = '203.0.113.42'
      full_ua = 'Mozilla/5.0 (X11; Linux x86_64) Chrome/119.0.0.0 Safari/537.36'

      logic = build_logic({ 'identifier' => secret.identifier }, ip: raw_ip, user_agent: full_ua)
      logic.process_params
      logic.process

      trail = Onetime::Organization.load(trail_org.objid)
      # Every stored byte of the trail's event details, read raw.
      detail = trail.secret_activity_detail
      raw    = detail.dbclient.hvals(detail.dbkey).join
      expect(raw).not_to be_empty
      expect(raw).not_to include(raw_ip)
      expect(raw).not_to include(full_ua)
      expect(raw).not_to include('119.0.0.0')
    end
  end

  # Passphrase oracle regression: the guess is verified ONLY on a committed
  # reveal (continue=true). A metadata-only request must learn nothing about a
  # guess -- no correct_passphrase in the payload, no difference between a right
  # and a wrong guess, and no rate-limit state written or cleared, because
  # nothing was checked. Without the gate, GET ?passphrase=guess&continue=false
  # is a free, non-destructive brute-force oracle.
  context 'passphrase-protected secrets and the continue gate' do
    before { secret.update_passphrase!('correct horse battery') }

    def attempts_key
      "passphrase:attempts:#{secret.identifier}"
    end

    # The message expectation must be set on logic.secret: build_logic ->
    # process_params already loaded this request's own instance from Redis.
    def probe(guess)
      logic = build_logic(
        { 'identifier' => secret.identifier, 'continue' => 'false', 'passphrase' => guess },
      )
      logic.process_params
      expect(logic.secret).not_to receive(:passphrase?)
      logic.process
      logic
    end

    context 'when continue is false on a passphrase-protected secret' do
      it 'never checks the guess, reveals nothing, and records no attempt' do
        logic = probe('correct horse battery')

        expect(logic.show_secret).to be false
        expect(logic.secret_value).to be_nil
        expect(logic.success_data[:details]).not_to have_key(:correct_passphrase)
        expect(logic.success_data[:record]).not_to have_key(:secret_value)
        expect(Onetime::Secret.dbclient.get(attempts_key)).to be_nil
      end

      it 'answers a wrong guess byte-identically to a right one' do
        correct = probe('correct horse battery').success_data[:details]
        wrong   = probe('nope').success_data[:details]

        expect(wrong).to eq(correct)
        expect(Onetime::Secret.dbclient.get(attempts_key)).to be_nil
      end
    end

    # Positive control for the attempts_key assertions above: a committed
    # wrong guess must write the key, otherwise the nil checks would pass
    # vacuously if the key format ever drifted from the limiter's.
    it 'records the attempt on a committed wrong guess' do
      logic = build_logic(
        { 'identifier' => secret.identifier, 'continue' => 'true', 'passphrase' => 'nope' },
      )
      logic.process_params
      logic.process

      expect(logic.show_secret).to be false
      expect(Onetime::Secret.dbclient.get(attempts_key).to_i).to eq(1)
    end

    it 'omits correct_passphrase from the details on a committed reveal too' do
      logic = build_logic(
        { 'identifier' => secret.identifier, 'continue' => 'true', 'passphrase' => 'correct horse battery' },
      )
      logic.process_params
      logic.process

      expect(logic.show_secret).to be true
      expect(logic.success_data[:details]).not_to have_key(:correct_passphrase)
    end
  end

  context 'when a concurrent request already won the reveal (this request loses)' do
    it 'does NOT emit the plaintext' do
      logic = build_logic({ 'identifier' => secret.identifier, 'continue' => 'true' })
      logic.process_params # loads this request's own :new instance

      # Hold viewable? true so process takes the reveal path and it is
      # secret.reveal! (not the viewable? guard) that withholds the plaintext by
      # losing the atomic claim to the concurrent winner. See reveal_secret_spec.
      allow(logic.secret).to receive(:viewable?).and_return(true)
      winner = Onetime::Secret.load(secret.identifier)
      expect(winner.revealed!).to be true

      logic.process

      expect(logic.show_secret).to be false
      expect(logic.secret_value).to be_nil
      expect(logic.success_data[:record]).not_to have_key(:secret_value)
    end
  end

  # Actor attribution on the ShowSecret reveal path (#3639). ShowSecret reveals
  # via reveal_secret/verify_owner, both of which now thread the actor context.
  context 'actor attribution (#3639)' do
    it 'records actor=creator when the authenticated owner reveals' do
      owner_objid = "objid_#{SecureRandom.hex(6)}"
      owner_pair  = Onetime::Receipt.spawn_pair(owner_objid, 3600, 'a secret value')
      org         = link_receipt_to_org!(owner_pair.first)

      logic = build_logic(
        { 'identifier' => owner_pair.last.identifier, 'continue' => 'true' },
        customer: owner_double(owner_objid),
      )
      logic.process_params
      logic.process

      expect(logic.secret_value).to eq('a secret value')
      event = org.secret_activity_events_page.first
      expect(event['kind']).to eq('revealed')
      expect(event['actor']).to eq('creator')
      expect(event['actor_id']).to eq(owner_objid)
    end

    it 'records actor=authenticated_other when an authenticated non-owner reveals' do
      owner_objid = "objid_#{SecureRandom.hex(6)}"
      other_objid = "objid_#{SecureRandom.hex(6)}"
      owner_pair  = Onetime::Receipt.spawn_pair(owner_objid, 3600, 'a secret value')
      org         = link_receipt_to_org!(owner_pair.first)

      logic = build_logic(
        { 'identifier' => owner_pair.last.identifier, 'continue' => 'true' },
        customer: owner_double(other_objid),
      )
      logic.process_params
      logic.process

      expect(logic.secret_value).to eq('a secret value')
      event = org.secret_activity_events_page.first
      expect(event['actor']).to eq('authenticated_other')
      expect(event['actor_id']).to eq(other_objid)
    end

    # THE privacy pin: an anonymous reveal of a guest link (owner_id nil, caller
    # objid nil) must be 'anonymous', never 'creator'.
    it 'records actor=anonymous for an anonymous reveal of a guest link (never creator)' do
      org = link_receipt_to_org!(receipt) # default pair is a guest secret

      logic = build_logic({ 'identifier' => secret.identifier, 'continue' => 'true' })
      logic.process_params
      logic.process

      expect(logic.secret_value).to eq('a secret value')
      event = org.secret_activity_events_page.first
      expect(event['kind']).to eq('revealed')
      expect(event['actor']).to eq('anonymous')
      expect(event['actor']).not_to eq('creator')
      expect(event).not_to have_key('actor_id')
    end
  end

  # Verification-flow coverage (verify_owner). verify_owner has no nil/
  # anonymous-owner guards -- it dereferences owner unconditionally -- so
  # every ShowSecret verification spec uses a real persisted owner. The
  # owner-nil and owner-anonymous error branches exist only in RevealSecret;
  # see reveal_secret_spec.rb for those.
  context 'when the secret is a verification secret' do
    # Unverified by default. Unique email each run -- the customer email index
    # in the shared test Redis persists across runs.
    let(:owner) do
      Onetime::Customer.create!(email: "show-verify-#{SecureRandom.hex(6)}@example.com")
    end
    let!(:pair) { Onetime::Receipt.spawn_pair(owner.objid, 3600, 'a secret value') }

    before do
      flag_as_verification!(secret)
      # The stamp runs through SetCustomerVerification, whose #call ends in
      # the deferred federation claim (#4754 review, round 3). Observed as a
      # seam, as in reveal_secret_spec.rb: the real claim finds no owned
      # workspace for a bare test customer and returns false.
      allow(Auth::Operations::EnsureDefaultWorkspace).to receive(:claim_pending_federation_for).and_call_original
    end

    context 'when an anonymous caller verifies the unverified owner' do
      it 'verifies the owner and reveals the plaintext' do
        logic = build_logic({ 'identifier' => secret.identifier, 'continue' => 'true' })
        logic.process_params
        logic.process

        expect(logic.show_secret).to be true
        expect(logic.secret_value).to eq('a secret value')
        expect(logic.success_data[:record][:secret_value]).to eq('a secret value')

        # Unlike RevealSecret, verify_owner does not delete reset_secret.
        reloaded = Onetime::Customer.load(owner.objid)
        expect(reloaded.verified?).to be true
        expect(reloaded.verified_by).to eq('email')

        # Consumed: the won claim destroys the record; the trailing access
        # telemetry only appends to the receipt timeline and cannot
        # resurrect the secret.
        expect(Onetime::Secret.load(secret.identifier)).to be_nil
      end

      # The only self-service mailbox proof in a simple-mode install run
      # without AUTHENTICATION_MODE, where a standard signup defers the
      # federated subscription claim (#4754 review, round 3). The link proves
      # the mailbox it was sent to and no other, so the claim runs for a link
      # sent to the owner's current address and is held to that address.
      it "runs the deferred federation claim for the owner's own address" do
        record_delivery!(secret, owner.email)
        logic = build_logic({ 'identifier' => secret.identifier, 'continue' => 'true' })
        logic.process_params
        logic.process

        expect(logic.secret_value).to eq('a secret value')
        expect(Auth::Operations::EnsureDefaultWorkspace).to have_received(:claim_pending_federation_for)
          .with(an_object_having_attributes(extid: owner.extid), own_address_only: true)
      end

      # A link sent to an earlier address proves that mailbox only. One minted
      # before the delivery address was recorded says nothing about which: it
      # verifies the owner, as the direct stamp did, and runs no claim
      # (RevealSecret is pinned the same way, end to end, in
      # reveal_secret_spec.rb).
      it 'refuses a link sent to another address, and leaves the owner unverified', :aggregate_failures do
        record_delivery!(secret, "show-elsewhere-#{SecureRandom.hex(6)}@example.com")
        logic = build_logic({ 'identifier' => secret.identifier, 'continue' => 'true' })
        logic.process_params

        expect { logic.process }.to raise_error(Onetime::FormError, /verification is not valid/i)

        expect(logic.secret_value).to be_nil
        expect(Onetime::Customer.load(owner.objid).verified?).to be(false)
        expect(Auth::Operations::EnsureDefaultWorkspace).not_to have_received(:claim_pending_federation_for)
      end

      it 'verifies the owner without the claim for a link that recorded no delivery address' do
        logic = build_logic({ 'identifier' => secret.identifier, 'continue' => 'true' })
        logic.process_params
        logic.process

        expect(logic.secret_value).to eq('a secret value')
        expect(Onetime::Customer.load(owner.objid).verified_by).to eq('email')
        expect(Auth::Operations::EnsureDefaultWorkspace).not_to have_received(:claim_pending_federation_for)
      end

      # The browser that opens the link has a guest session (its CSRF token at
      # least). Verifying clears it, as RevealSecret does.
      it "clears the visitor's guest session" do
        session = mock_session('csrf' => 'guest-token')
        logic   = build_logic({ 'identifier' => secret.identifier, 'continue' => 'true' }, session: session)
        logic.process_params
        logic.process

        expect(logic.secret_value).to eq('a secret value')
        expect(session).to be_empty
      end
    end

    context 'when logged in as the unverified owner' do
      # Second half of verify_owner's disjunction (cust.custid == owner.custid
      # && !owner.verified?). Covered here as well as in RevealSecret because
      # the reveal gate is duplicated per controller by design -- ShowSecret's
      # copy would otherwise be exercised nowhere.
      it 'verifies the owner and reveals the plaintext' do
        as_owner = double('Customer', custid: owner.custid, anonymous?: false, objid: owner.objid)
        session  = mock_session('csrf' => 'owner-token', 'external_id' => owner.extid)
        logic    = build_logic(
          { 'identifier' => secret.identifier, 'continue' => 'true' },
          customer: as_owner,
          session: session,
        )
        logic.process_params
        logic.process

        expect(logic.show_secret).to be true
        expect(logic.success_data[:record][:secret_value]).to eq('a secret value')
        expect(session).to be_empty # signed out; the owner signs in again

        reloaded = Onetime::Customer.load(owner.objid)
        expect(reloaded.verified?).to be true
        expect(reloaded.verified_by).to eq('email')
        expect(Onetime::Secret.load(secret.identifier)).to be_nil
      end
    end

    context 'when the owner is already verified' do
      # DIVERGENCE PIN -- current behavior, candidate for alignment:
      # verify_owner has no already-verified guard (its condition passes on
      # anonymous_user? alone), so an anonymous caller re-stamps a verified
      # owner. RevealSecret gates the same input on mailbox_verified?, so for
      # a stamp WITHOUT mailbox proof ('stripe_payment') both controllers
      # upgrade it to 'email' (reveal_secret_spec.rb pins that too); the
      # divergence is confined to a stamp that already IS mailbox proof,
      # pinned in the next example. If either controller changes, one of the
      # pins fails and forces a conscious decision instead of a silent shift.
      it 'reveals the plaintext and upgrades a stamp that is not mailbox proof to email' do
        owner.verified    = true
        owner.verified_by = 'stripe_payment'
        owner.save
        logic = build_logic({ 'identifier' => secret.identifier, 'continue' => 'true' })
        logic.process_params
        logic.process

        expect(logic.show_secret).to be true
        expect(logic.secret_value).to eq('a secret value')

        reloaded = Onetime::Customer.load(owner.objid)
        expect(reloaded.verified?).to be true
        expect(reloaded.verified_by).to eq('email') # provenance upgraded
        expect(Onetime::Secret.load(secret.identifier)).to be_nil
      end

      # #4754 review, round 3: the stamp goes through SetCustomerVerification,
      # which keeps a stored mailbox-proof stamp on a repeat
      # (#mailbox_proof_reaffirmed?) and still retries the claim, under the
      # same two limits as the first one. Before, this branch rewrote
      # 'colonel_admin' to 'email' (RevealSecret never did: its
      # mailbox_verified? gate skips the stamp entirely).
      it 'keeps an existing mailbox-proof stamp and still retries the own-address claim' do
        record_delivery!(secret, owner.email)
        owner.verified    = true
        owner.verified_by = 'colonel_admin'
        owner.save
        logic = build_logic({ 'identifier' => secret.identifier, 'continue' => 'true' })
        logic.process_params
        logic.process

        expect(logic.show_secret).to be true
        expect(logic.secret_value).to eq('a secret value')
        expect(Onetime::Secret.load(secret.identifier)).to be_nil

        reloaded = Onetime::Customer.load(owner.objid)
        expect(reloaded.verified?).to be true
        expect(reloaded.verified_by).to eq('colonel_admin') # NOT rewritten to 'email'
        expect(Auth::Operations::EnsureDefaultWorkspace).to have_received(:claim_pending_federation_for)
          .with(an_object_having_attributes(extid: owner.extid), own_address_only: true)
      end
    end

    # Same shape as reveal_secret_spec.rb: a link minted in simple mode and
    # followed after a switch to full auth mode. Rodauth owns verification
    # there, so the shared stamp records nothing (it builds no operation, so
    # no SQL is reached) and the reveal proceeds (#4754 review, round 3).
    context 'when the link is followed after a switch to full auth mode' do
      let(:auth_logger) { double('AuthLogger', info: nil) }

      before do
        allow(Onetime.auth_config).to receive(:mode).and_return('full')
        allow(Auth::Operations::SetCustomerVerification).to receive(:new).and_call_original
        allow(Auth::Operations::SetCustomerVerification).to receive(:auth_logger).and_return(auth_logger)
      end

      it 'reveals the plaintext, leaves the owner unverified and logs the skip' do
        logic = build_logic({ 'identifier' => secret.identifier, 'continue' => 'true' })
        logic.process_params
        logic.process

        expect(logic.show_secret).to be true
        expect(logic.secret_value).to eq('a secret value')
        expect(Onetime::Secret.load(secret.identifier)).to be_nil

        expect(Auth::Operations::SetCustomerVerification).not_to have_received(:new)
        reloaded = Onetime::Customer.load(owner.objid)
        expect(reloaded.verified?).to be false
        expect(reloaded.verified_by.to_s).to eq('')

        expect(auth_logger).to have_received(:info).with(
          /redeemed in full auth mode; Rodauth owns account verification there/,
          { customer: owner.extid },
        )
        expect(Auth::Operations::EnsureDefaultWorkspace).not_to have_received(:claim_pending_federation_for)
      end

      # verify_owner's anonymous half has no already-verified guard, so in
      # simple mode this input upgrades the stamp to 'email' (pinned above).
      # In full mode nothing is recorded, so the stamp stays as it was.
      it 'leaves a stamp without mailbox proof as it was' do
        owner.verified    = true
        owner.verified_by = 'stripe_payment'
        owner.save
        logic = build_logic({ 'identifier' => secret.identifier, 'continue' => 'true' })
        logic.process_params
        logic.process

        expect(logic.secret_value).to eq('a secret value')
        reloaded = Onetime::Customer.load(owner.objid)
        expect(reloaded.verified_by).to eq('stripe_payment')
        expect(reloaded.mailbox_verified?).to be false
      end
    end

    context 'when already logged in as a different user' do
      it 'raises a form error and neither consumes nor previews the secret' do
        other   = double('Customer', custid: 'cust_other', anonymous?: false, objid: 'objid_other')
        session = mock_session('csrf' => 'other-token', 'external_id' => 'ext_other')
        logic   = build_logic(
          { 'identifier' => secret.identifier, 'continue' => 'true' },
          customer: other,
          session: session,
        )
        logic.process_params

        # Hardcoded message (not i18n) -- safe to match.
        expect { logic.process }.to raise_error(Onetime::FormError, /already logged in/)

        # The raise short-circuits process, so the secret stays :new and
        # viewable (state is never advanced on a read anyway; #3633).
        reloaded = Onetime::Secret.load(secret.identifier)
        expect(reloaded.state).to eq('new')
        expect(reloaded.viewable?).to be true
        expect(Onetime::Customer.load(owner.objid).verified?).to be false
        expect(session).not_to be_empty # the refusal does not sign them out
      end
    end

    context 'when a concurrent request already won the reveal (this request loses)' do
      it 'still verifies the owner but does NOT emit the plaintext' do
        logic = build_logic({ 'identifier' => secret.identifier, 'continue' => 'true' })
        logic.process_params # loads this request's own :new instance

        # Hold the race window open -- same recipe as the loser spec above: it
        # must be reveal!'s atomic claim, not the viewable? guard, that
        # withholds the plaintext.
        allow(logic.secret).to receive(:viewable?).and_return(true)
        winner = Onetime::Secret.load(secret.identifier)
        expect(winner.revealed!).to be true

        logic.process

        expect(logic.show_secret).to be false
        expect(logic.secret_value).to be_nil
        expect(logic.success_data[:record]).not_to have_key(:secret_value)

        # ASYMMETRY PIN -- intentional current behavior: verify_owner mutates
        # the owner BEFORE secret.reveal!, so a losing racer still verifies
        # the account. Verification is idempotent bookkeeping; only the
        # PLAINTEXT is single-winner. If that ordering ever changes, these
        # assertions force a conscious decision instead of a silent shift.
        reloaded = Onetime::Customer.load(owner.objid)
        expect(reloaded.verified?).to be true
        expect(reloaded.verified_by).to eq('email')

        # The lost claim marks the loser's in-memory state 'revealed'; the
        # trailing access telemetry cannot resurrect the destroyed record.
        expect(Onetime::Secret.load(secret.identifier)).to be_nil
      end
    end
  end
end
