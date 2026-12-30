# spec/integration/simple/receipt_burn_response_spec.rb
#
# frozen_string_literal: true

# The V2 and V3 burn endpoints report the receipt after the burn (#4835).
#
# BurnSecret loaded the receipt before Secret#burned! cascaded the burn
# through a separate, freshly loaded instance, then serialized its own stale
# copy: state "new", is_burned false, and a share link to the secret it had
# just destroyed. These examples drive every V2/V3 burn route through the full
# Rack stack and check the response against the persisted receipt, a
# follow-up fetch, and the secret's absence. V1 has its own shape and is
# covered in apps/api/v1/spec/integration/simple/v1_burn_receipt_spec.rb.

require_relative '../integration_spec_helper'

RSpec.describe 'Burn responses report the post-burn receipt (#4835)', type: :integration do
  include_context 'auth_rack_test'

  let(:app) do
    @receipt_burn_response_app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  let(:password) { 'Burn-Response1234!' }

  before(:all) do
    Onetime.boot! :test
  end

  before do
    clear_cookies
  end

  # Anonymous JSON POST: an /api/ request with no authenticated session
  # needs no CSRF token.
  def anonymous_post(path, payload)
    post path,
      payload.to_json,
      { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
  end

  # @return [Array(String, String)] the receipt and secret identifiers
  def receipt_and_secret_ids
    expect(last_response.status).to eq(200), last_response.body
    record = JSON.parse(last_response.body)['record']
    [record.dig('receipt', 'identifier'), record.dig('secret', 'identifier')]
  end

  def sign_in!
    customer = Onetime::Customer.new(email: "burn-response-#{SecureRandom.hex(8)}@example.com")
    customer.update_passphrase(password)
    customer.verified = 'true'
    customer.save

    post_json '/auth/login', { login: customer.email, password: password }
    expect(last_response.status).to eq(200), last_response.body
  end

  # Checks the burn response in last_response against the burn that happened:
  # the post-burn state and flags, no link or key for the destroyed secret,
  # the secret gone, and the persisted receipt burned.
  #
  # @return [Hash] the response record, for comparison with a fetch
  def expect_post_burn_receipt(receipt_id:, secret_id:)
    expect(last_response.status).to eq(200), last_response.body
    body   = JSON.parse(last_response.body)
    record = body['record']

    expect(body['success']).to be true
    expect(body.dig('details', 'title')).to eq('Secret burned')
    expect(record['identifier']).to eq(receipt_id)
    expect(record['state']).to eq('burned')
    expect(record['is_burned']).to be true
    expect(record['is_destroyed']).to be true
    expect(record['burned']).to be_a(Integer)
    expect(record['share_path']).to be_nil
    expect(record['share_url']).to be_nil
    expect(record).not_to have_key('secret_identifier')
    expect(last_response.body).not_to include(secret_id)

    expect(Onetime::Secret.load(secret_id)).to be_nil
    expect(Onetime::Receipt.load(receipt_id).state).to eq('burned')

    record
  end

  def expect_fetch_to_agree(fetched_response, burned_record)
    expect(fetched_response.status).to eq(200), fetched_response.body
    fetched = JSON.parse(fetched_response.body)['record']

    %w[state is_burned is_destroyed burned share_path share_url].each do |field|
      expect(fetched[field]).to eq(burned_record[field]),
        "#{field}: fetch=#{fetched[field].inspect} burn=#{burned_record[field].inspect}"
    end
    expect(fetched).not_to have_key('secret_identifier')
  end

  {
    'POST /api/v2/receipt/:identifier/burn' => ['/api/v2/receipt/%s/burn', '/api/v2/receipt/%s'],
    'POST /api/v2/private/:identifier/burn' => ['/api/v2/private/%s/burn', '/api/v2/private/%s'],
    'POST /api/v2/guest/receipt/:identifier/burn' => ['/api/v2/guest/receipt/%s/burn', '/api/v2/guest/receipt/%s'],
  }.each do |label, (burn_path, show_path)|
    describe label do
      it 'reports the burned receipt and agrees with a follow-up fetch' do
        anonymous_post '/api/v2/secret/conceal', { secret: { secret: 'v2 burn response', ttl: 3600 } }
        receipt_id, secret_id = receipt_and_secret_ids

        anonymous_post format(burn_path, receipt_id), { continue: true }
        burned = expect_post_burn_receipt(receipt_id: receipt_id, secret_id: secret_id)

        get format(show_path, receipt_id), {}, { 'HTTP_ACCEPT' => 'application/json' }
        expect_fetch_to_agree(last_response, burned)
      end
    end
  end

  describe 'POST /api/v3/guest/receipt/:identifier/burn' do
    it 'reports the burned receipt and agrees with a follow-up fetch' do
      anonymous_post '/api/v3/guest/secret/conceal', { secret: { secret: 'v3 guest burn response', ttl: 3600 } }
      receipt_id, secret_id = receipt_and_secret_ids

      anonymous_post "/api/v3/guest/receipt/#{receipt_id}/burn", { continue: true }
      burned = expect_post_burn_receipt(receipt_id: receipt_id, secret_id: secret_id)

      get "/api/v3/guest/receipt/#{receipt_id}", {}, { 'HTTP_ACCEPT' => 'application/json' }
      expect_fetch_to_agree(last_response, burned)
    end
  end

  describe 'POST /api/v3/receipt/:identifier/burn (session-authenticated)' do
    before do
      skip 'requires simple auth mode' unless Onetime.auth_config.simple_enabled?
    end

    it 'reports the burned receipt and agrees with a follow-up fetch' do
      sign_in!

      post_json '/api/v3/secret/conceal', { secret: { secret: 'v3 session burn response', ttl: 3600 } }
      receipt_id, secret_id = receipt_and_secret_ids

      post_json "/api/v3/receipt/#{receipt_id}/burn", { continue: true }
      burned = expect_post_burn_receipt(receipt_id: receipt_id, secret_id: secret_id)

      get_json "/api/v3/receipt/#{receipt_id}"
      expect_fetch_to_agree(last_response, burned)
    end
  end

  # A burn without continue=true is refused (#4878): 422 on the continue
  # field, and the secret stays in place. A follow-up fetch then includes
  # secret_identifier under the usual rule (Receipt#offers_secret?): only
  # while the receipt still offers the secret.
  {
    'POST /api/v2/receipt/:identifier/burn' => ['/api/v2/secret/conceal', '/api/v2/receipt/%s'],
    'POST /api/v3/guest/receipt/:identifier/burn' => ['/api/v3/guest/secret/conceal', '/api/v3/guest/receipt/%s'],
  }.each do |label, (conceal_path, show_path)|
    describe "#{label} with continue=false" do
      # @return [Hash] the fetch record after the refused burn
      def refused_burn_then_fetch(show_path, receipt_id)
        anonymous_post format("#{show_path}/burn", receipt_id), { continue: false }
        expect(last_response.status).to eq(422), last_response.body
        refusal = JSON.parse(last_response.body)
        expect(refusal).to include('field' => 'continue', 'error_type' => 'missing')
        expect(refusal).not_to have_key('record')

        get format(show_path, receipt_id), {}, { 'HTTP_ACCEPT' => 'application/json' }
        expect(last_response.status).to eq(200), last_response.body
        JSON.parse(last_response.body)['record']
      end

      it 'refuses, keeps the secret, and the fetch includes secret_identifier for a secret without a passphrase' do
        anonymous_post conceal_path, { secret: { secret: 'uncommitted plain', ttl: 3600 } }
        receipt_id, secret_id = receipt_and_secret_ids

        fetched = refused_burn_then_fetch(show_path, receipt_id)

        expect(fetched['secret_identifier']).to eq(secret_id)
        expect(Onetime::Secret.load(secret_id)&.viewable?).to be true
      end

      it 'refuses, keeps the secret, and the fetch omits secret_identifier for a passphrase-protected secret' do
        anonymous_post conceal_path,
          { secret: { secret: 'uncommitted passphrase', ttl: 3600, passphrase: 'correct horse battery' } }
        receipt_id, secret_id = receipt_and_secret_ids

        fetched = refused_burn_then_fetch(show_path, receipt_id)

        expect(fetched).not_to have_key('secret_identifier')
        expect(fetched['share_url']).to end_with("/secret/#{secret_id}")
        expect(Onetime::Secret.load(secret_id)&.viewable?).to be true
      end

      it 'refuses, and the fetch omits secret_identifier for a previewed receipt' do
        anonymous_post conceal_path, { secret: { secret: 'uncommitted previewed', ttl: 3600 } }
        receipt_id, secret_id = receipt_and_secret_ids
        receipt       = Onetime::Receipt.load(receipt_id)
        receipt.state = 'previewed'
        receipt.save

        fetched = refused_burn_then_fetch(show_path, receipt_id)

        expect(fetched).not_to have_key('secret_identifier')
        expect(fetched['share_url']).to end_with("/secret/#{secret_id}")
      end
    end
  end

  # The secret is gone before the burn request arrives. The request burned
  # nothing, so no route answers success: each reports the receipt as it is
  # stored, the same answer a burn that loses the race to a reveal gets.
  describe 'a burn of a secret that is already gone' do
    # Checks the burn response in last_response against a receipt whose
    # secret was consumed earlier: success false, the stored state, and no
    # link or key for the secret.
    def expect_nothing_burned(receipt_id:, secret_id:, state:)
      expect(last_response.status).to eq(200), last_response.body
      body = JSON.parse(last_response.body)

      expect(body['success']).to be(false), last_response.body
      expect(body.dig('details', 'title')).to eq('Secret not burned')
      record = body['record']
      expect(record['identifier']).to eq(receipt_id)
      expect(record['state']).to eq(state)
      expect(record['share_path']).to be_nil
      expect(record['share_url']).to be_nil
      expect(record).not_to have_key('secret_identifier')
      expect(last_response.body).not_to include(secret_id)

      expect(Onetime::Receipt.load(receipt_id).state).to eq(state)
    end

    # The recipient opens the link: the ordinary order of events, no race.
    def expect_revealed(value)
      expect(last_response.status).to eq(200), last_response.body
      expect(JSON.parse(last_response.body).dig('record', 'secret_value')).to eq(value)
    end

    {
      'POST /api/v2/receipt/:identifier/burn' => '/api/v2/receipt/%s/burn',
      'POST /api/v2/private/:identifier/burn' => '/api/v2/private/%s/burn',
      'POST /api/v2/guest/receipt/:identifier/burn' => '/api/v2/guest/receipt/%s/burn',
      'POST /api/v3/guest/receipt/:identifier/burn' => '/api/v3/guest/receipt/%s/burn',
    }.each do |label, burn_path|
      describe label do
        it 'answers success: false with the revealed receipt after a reveal' do
          anonymous_post '/api/v2/secret/conceal', { secret: { secret: 'read before the burn', ttl: 3600 } }
          receipt_id, secret_id = receipt_and_secret_ids
          anonymous_post "/api/v3/guest/secret/#{secret_id}/reveal", { continue: true }
          expect_revealed('read before the burn')

          anonymous_post format(burn_path, receipt_id), { continue: true }

          expect_nothing_burned(receipt_id: receipt_id, secret_id: secret_id, state: 'revealed')
          expect(JSON.parse(last_response.body).dig('record', 'is_burned')).to be false
          expect(Onetime::Receipt.load(receipt_id).burned.to_i).to eq(0)
        end

        it 'answers success: false with the burned receipt on a second burn' do
          anonymous_post '/api/v2/secret/conceal', { secret: { secret: 'burned once', ttl: 3600 } }
          receipt_id, secret_id = receipt_and_secret_ids
          anonymous_post format(burn_path, receipt_id), { continue: true }
          expect_post_burn_receipt(receipt_id: receipt_id, secret_id: secret_id)

          anonymous_post format(burn_path, receipt_id), { continue: true }

          expect_nothing_burned(receipt_id: receipt_id, secret_id: secret_id, state: 'burned')
        end
      end
    end

    describe 'POST /api/v3/receipt/:identifier/burn (session-authenticated)' do
      before do
        skip 'requires simple auth mode' unless Onetime.auth_config.simple_enabled?
      end

      it 'answers success: false with the revealed receipt after a reveal' do
        sign_in!
        post_json '/api/v3/secret/conceal', { secret: { secret: 'read before the session burn', ttl: 3600 } }
        receipt_id, secret_id = receipt_and_secret_ids
        post_json "/api/v3/guest/secret/#{secret_id}/reveal", { continue: true }
        expect_revealed('read before the session burn')

        post_json "/api/v3/receipt/#{receipt_id}/burn", { continue: true }

        expect_nothing_burned(receipt_id: receipt_id, secret_id: secret_id, state: 'revealed')
      end
    end

    # No guess is checked against a secret that is gone, so a wrong
    # passphrase gets the answer a right one gets.
    it 'gives a wrong passphrase the same answer after a reveal' do
      anonymous_post '/api/v3/guest/secret/conceal',
        { secret: { secret: 'read with the passphrase', ttl: 3600, passphrase: 'correct horse battery' } }
      receipt_id, secret_id = receipt_and_secret_ids
      anonymous_post "/api/v3/guest/secret/#{secret_id}/reveal",
        { continue: true, passphrase: 'correct horse battery' }
      expect_revealed('read with the passphrase')

      anonymous_post "/api/v3/guest/receipt/#{receipt_id}/burn", { continue: true, passphrase: 'wrong' }

      expect_nothing_burned(receipt_id: receipt_id, secret_id: secret_id, state: 'revealed')
      expect(Onetime::Secret.dbclient.keys("passphrase:*#{secret_id}*")).to be_empty
    end

    # A TTL expiry removes the secret key and runs no application code, so
    # the stored receipt is still in its live state. Deleting the key is
    # exactly what the expiry does. The burn marks the receipt as the
    # receipt view does, so the two answers agree.
    it 'reports the receipt as a follow-up fetch does when the secret record is gone' do
      anonymous_post '/api/v3/guest/secret/conceal', { secret: { secret: 'gone unread', ttl: 3600 } }
      receipt_id, secret_id = receipt_and_secret_ids
      expect(Onetime::Secret.dbclient.del(Onetime::Secret.load(secret_id).dbkey)).to eq(1)

      anonymous_post "/api/v3/guest/receipt/#{receipt_id}/burn", { continue: true }

      expect_nothing_burned(receipt_id: receipt_id, secret_id: secret_id, state: 'orphaned')
      burn_record = JSON.parse(last_response.body)['record']
      expect(burn_record['is_destroyed']).to be true

      get "/api/v3/guest/receipt/#{receipt_id}", {}, { 'HTTP_ACCEPT' => 'application/json' }
      expect_fetch_to_agree(last_response, burn_record)
    end

    # Another request consumes the secret while the burn runs: after the burn
    # has loaded the secret, and right before the given call on it.
    def consume_before(method_name, secret_id)
      consumed = false
      allow_any_instance_of(Onetime::Secret).to receive(method_name).and_wrap_original do |original, *args, **opts|
        unless consumed
          consumed = true
          yield Onetime::Secret.load(secret_id)
        end
        original.call(*args, **opts)
      end
    end

    {
      'before the burn looks at its state' => :viewable?,
      'before the burn claims it' => :burned!,
    }.each do |moment, method_name|
      describe "when a reveal takes the secret #{moment}" do
        {
          'POST /api/v2/guest/receipt/:identifier/burn' => '/api/v2/guest/receipt/%s/burn',
          'POST /api/v3/guest/receipt/:identifier/burn' => '/api/v3/guest/receipt/%s/burn',
        }.each do |label, burn_path|
          it "#{label} answers success: false with the revealed receipt" do
            anonymous_post '/api/v3/guest/secret/conceal', { secret: { secret: 'read during the burn', ttl: 3600 } }
            receipt_id, secret_id = receipt_and_secret_ids
            consume_before(method_name, secret_id, &:revealed!)

            anonymous_post format(burn_path, receipt_id), { continue: true }

            expect_nothing_burned(receipt_id: receipt_id, secret_id: secret_id, state: 'revealed')
          end
        end

        it 'answers the same for a right passphrase' do
          anonymous_post '/api/v3/guest/secret/conceal',
            { secret: { secret: 'read during the burn', ttl: 3600, passphrase: 'correct horse battery' } }
          receipt_id, secret_id = receipt_and_secret_ids
          consume_before(method_name, secret_id, &:revealed!)

          anonymous_post "/api/v3/guest/receipt/#{receipt_id}/burn",
            { continue: true, passphrase: 'correct horse battery' }

          expect_nothing_burned(receipt_id: receipt_id, secret_id: secret_id, state: 'revealed')
        end

        # The request that consumed the secret has not moved the receipt yet.
        # The burn leaves that to it, and gives no link to a secret that is
        # gone.
        it 'gives no link while the receipt is still in its live state' do
          anonymous_post '/api/v3/guest/secret/conceal', { secret: { secret: 'read during the burn', ttl: 3600 } }
          receipt_id, secret_id = receipt_and_secret_ids
          consume_before(method_name, secret_id) { |secret| secret.dbclient.del(secret.dbkey) }

          anonymous_post "/api/v3/guest/receipt/#{receipt_id}/burn", { continue: true }

          expect_nothing_burned(receipt_id: receipt_id, secret_id: secret_id, state: 'new')
        end

        it 'refuses a guest while the guest receipt route is off' do
          anonymous_post '/api/v3/guest/secret/conceal', { secret: { secret: 'read during the burn', ttl: 3600 } }
          receipt_id, secret_id = receipt_and_secret_ids
          conf = OT.conf
          allow(conf).to receive(:get).and_call_original
          allow(conf).to receive(:get).with(%w[site interface api guest_routes receipt], nil).and_return(false)
          consume_before(method_name, secret_id, &:revealed!)

          anonymous_post "/api/v3/guest/receipt/#{receipt_id}/burn", { continue: true }

          expect(last_response.status).to eq(403), last_response.body
          body = JSON.parse(last_response.body)
          expect(body['code']).to eq('GUEST_RECEIPT_DISABLED')
          expect(body).not_to have_key('record')
        end
      end
    end

    # The answer for a secret that is gone is the receipt, and the request
    # destroys nothing, so a guest needs the guest receipt route for it. The
    # guest burn route stays on.
    describe 'for a guest when the guest receipt route is off' do
      before do
        conf = OT.conf
        allow(conf).to receive(:get).and_call_original
        allow(conf).to receive(:get).with(%w[site interface api guest_routes receipt], nil).and_return(false)
      end

      {
        'POST /api/v2/receipt/:identifier/burn' => '/api/v2/receipt/%s/burn',
        'POST /api/v2/private/:identifier/burn' => '/api/v2/private/%s/burn',
        'POST /api/v2/guest/receipt/:identifier/burn' => '/api/v2/guest/receipt/%s/burn',
        'POST /api/v3/guest/receipt/:identifier/burn' => '/api/v3/guest/receipt/%s/burn',
      }.each do |label, burn_path|
        it "#{label} refuses as the receipt view does, with no receipt in the answer" do
          anonymous_post '/api/v2/secret/conceal', { secret: { secret: 'read before the burn', ttl: 3600 } }
          receipt_id, secret_id = receipt_and_secret_ids
          anonymous_post "/api/v3/guest/secret/#{secret_id}/reveal", { continue: true }
          expect_revealed('read before the burn')

          anonymous_post format(burn_path, receipt_id), { continue: true }

          expect(last_response.status).to eq(403), last_response.body
          body = JSON.parse(last_response.body)
          expect(body['code']).to eq('GUEST_RECEIPT_DISABLED')
          expect(body).not_to have_key('record')
          expect(body).not_to have_key('success')
        end
      end

      it 'leaves the receipt of a secret that is gone as it is stored' do
        anonymous_post '/api/v3/guest/secret/conceal', { secret: { secret: 'gone unread', ttl: 3600 } }
        receipt_id, secret_id = receipt_and_secret_ids
        expect(Onetime::Secret.dbclient.del(Onetime::Secret.load(secret_id).dbkey)).to eq(1)

        anonymous_post "/api/v3/guest/receipt/#{receipt_id}/burn", { continue: true }

        expect(last_response.status).to eq(403), last_response.body
        expect(Onetime::Receipt.load(receipt_id).state).to eq('new')
      end
    end
  end

  # The guest burn route is on and the guest receipt route is off. A live
  # secret is burned, because the operator left the burn route on. The answer
  # is the outcome only: the receipt record is what the receipt route refuses.
  describe 'a guest burn of a live secret when the guest receipt route is off' do
    # The complete answer. Each value is fixed, so nothing in it comes from
    # the receipt.
    let(:outcome_only_answer) do
      {
        'success' => true,
        'details' => {
          'type' => 'record',
          'title' => 'Secret burned',
          'display_lines' => 0,
          'display_feedback' => false,
          'no_cache' => true,
          'view_count' => 0,
          'has_passphrase' => false,
          'can_decrypt' => false,
          'show_secret' => false,
          'show_secret_link' => false,
          'show_receipt_link' => false,
          'show_receipt' => false,
          'show_recipients' => false,
          'is_orphaned' => false,
        },
      }
    end

    def guest_receipt_route_off!
      conf = OT.conf
      allow(conf).to receive(:get).and_call_original
      allow(conf).to receive(:get).with(%w[site interface api guest_routes receipt], nil).and_return(false)
    end

    # Checks the burn response in last_response: the burn happened, the
    # answer has no receipt, and the stored receipt is burned.
    def expect_burned_without_receipt(receipt_id:, secret_id:)
      expect(last_response.status).to eq(200), last_response.body
      expect(JSON.parse(last_response.body)).to eq(outcome_only_answer)
      expect(last_response.body).not_to include(receipt_id)
      expect(last_response.body).not_to include(secret_id)

      expect(Onetime::Secret.load(secret_id)).to be_nil
      persisted = Onetime::Receipt.load(receipt_id)
      expect(persisted.state).to eq('burned')
      expect(persisted.burned.to_i).to be_positive
    end

    def expect_secret_kept(secret_id)
      expect(JSON.parse(last_response.body)).not_to have_key('record')
      expect(Onetime::Secret.load(secret_id)&.viewable?).to be true
    end

    {
      'POST /api/v2/receipt/:identifier/burn' => ['/api/v2/receipt/%s/burn', '/api/v2/receipt/%s'],
      'POST /api/v2/private/:identifier/burn' => ['/api/v2/private/%s/burn', '/api/v2/private/%s'],
      'POST /api/v2/guest/receipt/:identifier/burn' => ['/api/v2/guest/receipt/%s/burn', '/api/v2/guest/receipt/%s'],
      'POST /api/v3/guest/receipt/:identifier/burn' => ['/api/v3/guest/receipt/%s/burn', '/api/v3/guest/receipt/%s'],
    }.each do |label, (burn_path, show_path)|
      describe label do
        it 'burns the secret and answers with the outcome only' do
          anonymous_post '/api/v3/guest/secret/conceal', { secret: { secret: 'live', ttl: 3600 } }
          receipt_id, secret_id = receipt_and_secret_ids
          guest_receipt_route_off!

          anonymous_post format(burn_path, receipt_id), { continue: true }

          expect_burned_without_receipt(receipt_id: receipt_id, secret_id: secret_id)

          # The receipt view refuses the same guest.
          get format(show_path, receipt_id), {}, { 'HTTP_ACCEPT' => 'application/json' }
          expect(last_response.status).to eq(403), last_response.body
          expect(JSON.parse(last_response.body)['code']).to eq('GUEST_RECEIPT_DISABLED')
        end

        it 'gives nothing of a receipt that has recipients and a memo' do
          anonymous_post '/api/v3/guest/secret/conceal', { secret: { secret: 'live', ttl: 3600 } }
          receipt_id, secret_id = receipt_and_secret_ids
          receipt = Onetime::Receipt.load(receipt_id)
          receipt.recipients = 'recipient@example.com'
          receipt.memo       = 'quarterly figures'
          receipt.save
          guest_receipt_route_off!

          anonymous_post format(burn_path, receipt_id), { continue: true }

          expect_burned_without_receipt(receipt_id: receipt_id, secret_id: secret_id)
          expect(last_response.body).not_to include('quarterly figures')
        end

        it 'answers the same for a right passphrase' do
          anonymous_post '/api/v3/guest/secret/conceal',
            { secret: { secret: 'live', ttl: 3600, passphrase: 'correct horse battery' } }
          receipt_id, secret_id = receipt_and_secret_ids
          guest_receipt_route_off!

          anonymous_post format(burn_path, receipt_id), { continue: true, passphrase: 'correct horse battery' }

          expect_burned_without_receipt(receipt_id: receipt_id, secret_id: secret_id)
        end

        it 'refuses a wrong passphrase with no receipt and keeps the secret' do
          anonymous_post '/api/v3/guest/secret/conceal',
            { secret: { secret: 'live', ttl: 3600, passphrase: 'correct horse battery' } }
          receipt_id, secret_id = receipt_and_secret_ids
          guest_receipt_route_off!

          anonymous_post format(burn_path, receipt_id), { continue: true, passphrase: 'wrong' }

          expect(last_response.status).to eq(422), last_response.body
          expect_secret_kept(secret_id)
        end

        it 'refuses a burn without continue=true with no receipt and keeps the secret' do
          anonymous_post '/api/v3/guest/secret/conceal', { secret: { secret: 'live', ttl: 3600 } }
          receipt_id, secret_id = receipt_and_secret_ids
          guest_receipt_route_off!

          anonymous_post format(burn_path, receipt_id), { continue: false }

          expect(last_response.status).to eq(422), last_response.body
          expect(JSON.parse(last_response.body)).to include('field' => 'continue', 'error_type' => 'missing')
          expect_secret_kept(secret_id)
        end
      end
    end

    # The setting applies to a guest only. A caller with a session gets the
    # receipt, as with the receipt route on.
    describe 'POST /api/v3/receipt/:identifier/burn (session-authenticated)' do
      before do
        skip 'requires simple auth mode' unless Onetime.auth_config.simple_enabled?
      end

      it 'reports the burned receipt' do
        sign_in!
        post_json '/api/v3/secret/conceal', { secret: { secret: 'v3 session burn response', ttl: 3600 } }
        receipt_id, secret_id = receipt_and_secret_ids
        guest_receipt_route_off!

        post_json "/api/v3/receipt/#{receipt_id}/burn", { continue: true }

        expect_post_burn_receipt(receipt_id: receipt_id, secret_id: secret_id)
      end
    end

    # A caller with a session is not a guest on a guest path either. The
    # receipt view gives this caller the receipt, and so does the burn.
    describe 'POST /api/v3/guest/receipt/:identifier/burn (session-authenticated)' do
      before do
        skip 'requires simple auth mode' unless Onetime.auth_config.simple_enabled?
      end

      it 'reports the burned receipt, as the receipt view gives it' do
        sign_in!
        post_json '/api/v3/secret/conceal', { secret: { secret: 'session on a guest path', ttl: 3600 } }
        receipt_id, secret_id = receipt_and_secret_ids
        guest_receipt_route_off!

        get "/api/v3/guest/receipt/#{receipt_id}", {}, { 'HTTP_ACCEPT' => 'application/json' }
        expect(last_response.status).to eq(200), last_response.body

        post_json "/api/v3/guest/receipt/#{receipt_id}/burn", { continue: true }

        expect_post_burn_receipt(receipt_id: receipt_id, secret_id: secret_id)
      end
    end
  end
end
