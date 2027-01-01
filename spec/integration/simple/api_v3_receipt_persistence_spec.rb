# frozen_string_literal: true

require_relative '../integration_spec_helper'
require 'onetime/operations/memberships/add'
require 'onetime/operations/memberships/remove'
require 'onetime/operations/memberships/entitlement_override'

RSpec.describe 'Mounted V2/V3 receipt persistence', type: :integration do
  include_context 'auth_rack_test'

  let(:app) do
    @receipt_persistence_app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  before(:all) { Onetime.boot! :test }

  before do
    clear_cookies
    header 'Authorization', nil
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
    customer = Onetime::Customer.new(email: "receipt-persistence-#{SecureRandom.hex(8)}@example.com")
    customer.update_passphrase('Receipt-Persistence1234!')
    customer.verified = 'true'
    customer.apitoken = SecureRandom.hex(20)
    customer.save
    post_json '/auth/login', { login: customer.email, password: 'Receipt-Persistence1234!' }
    expect(last_response.status).to eq(200), last_response.body
    @receipt_customer = customer
  end

  def patch_memo(path, memo = 'mounted concurrent memo', **options)
    patch path, { memo: memo, **options }.to_json,
      { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json',
        'HTTP_X_CSRF_TOKEN' => fetch_csrf_token }
  end

  # Names the organization the following requests act in, as the dashboard
  # does on every request. nil sends no organization header.
  def act_in(organization)
    header 'O-Organization-ID', organization&.objid
  end

  # The signed-in customer joins the organization and files a receipt there.
  #
  # @return [String] the receipt identifier
  def file_receipt_in(organization, prefix)
    added = Onetime::Operations::Memberships::Add.new(
      org: organization, customer: @receipt_customer, actor: 'spec',
    ).call
    expect(added.status).to eq(:success)

    act_in(organization)
    post_json "#{prefix}/secret/conceal", { secret: { secret: 'filed in an organization', ttl: 3600 } }
    expect(last_response.status).to eq(200), last_response.body
    receipt_id = JSON.parse(last_response.body).dig('record', 'receipt', 'identifier')
    expect(Onetime::Receipt.load(receipt_id).org_id).to eq(organization.objid)
    receipt_id
  end

  def expect_memo_written(path, receipt_id, memo)
    patch_memo(path, memo)
    expect(last_response.status).to eq(200), last_response.body
    expect(Onetime::Receipt.load(receipt_id).memo).to eq(memo)
  end

  def expect_memo_refused(path, receipt_id, kept:)
    patch_memo(path, 'refused memo')
    expect(last_response.status).to eq(403), last_response.body
    expect(Onetime::Receipt.load(receipt_id).memo).to eq(kept)
  end

  ['/api/v2', '/api/v3'].each do |prefix|
    describe prefix do
      before do
        basic_authorize @receipt_customer.email, @receipt_customer.apitoken if prefix == '/api/v2'
      end

      describe 'memo sanitization' do
        let(:receipt_id) do
          post_json "#{prefix}/secret/generate", { secret: { ttl: 3600 } }
          expect(last_response.status).to eq(200), last_response.body
          json_response.dig('record', 'receipt', 'identifier')
        end
        let(:path) { "#{prefix}/receipt/#{receipt_id}" }

        before do
          expect_memo_written(path, receipt_id, 'keep this memo')
          allow(Sanitize).to receive(:fragment).and_call_original
        end

        def expect_failed_edit
          patch_memo(path, 'failed edit')
          expect(Onetime::Receipt.load(receipt_id).memo).to eq('keep this memo')
          expect(last_response.status).to eq(422), last_response.body
          expect(json_response.fetch('field')).to eq('memo')
          expect_memo_written(path, receipt_id, '')
        end

        it 'keeps the latest memo until the sender confirms that version' do
          patch_memo(path, 'other tab', expected_memo: 'keep this memo')
          expect(last_response.status).to eq(200)
          patch_memo(path, 'my draft', expected_memo: 'keep this memo')
          expect(last_response.status).to eq(422)
          expect(json_response).to include('field' => 'memo', 'error_type' => 'conflict')
          expect(json_response.fetch('details')).to eq('memo' => 'other tab')
          expect(Onetime::Receipt.load(receipt_id).memo).to eq('other tab')

          patch_memo(path, 'my draft', expected_memo: 'other tab')
          expect(last_response.status).to eq(200)
          expect(Onetime::Receipt.load(receipt_id).memo).to eq('my draft')
        end

        it 'does not treat a malformed comparison as an unconditional edit' do
          patch_memo(path, '', expected_memo: [])
          expect(last_response.status).to eq(422)
          expect(Onetime::Receipt.load(receipt_id).memo).to eq('keep this memo')
        end

        it 'preserves the memo on a sanitizer error but permits an explicit clear' do
          expect(Sanitize).to receive(:fragment).with('failed edit').and_raise(ArgumentError)
          expect_failed_edit
        end

        it 'preserves the memo on a final entity decode error but permits an explicit clear' do
          allow(Sanitize).to receive(:fragment).with('failed edit').and_return('failed edit')
          allow(Nokogiri::HTML5).to receive(:fragment).and_call_original
          expect(Nokogiri::HTML5).to receive(:fragment).with('failed edit').and_raise(ArgumentError)
          expect_failed_edit
        end
      end

      it 'does not repeat creator plaintext when PATCH resumes after a real guest preview' do
        post_json "#{prefix}/secret/generate", { secret: { ttl: 3600 } }
        expect(last_response.status).to eq(200), last_response.body
        receipt_id = JSON.parse(last_response.body).dig('record', 'receipt', 'identifier')
        expect(receipt_id).to be_a(String)
        first_value = nil
        first_marker = nil
        interleavings = 0

        # Pause only scheduling: authentication, ownership, entitlement checks,
        # both Rack requests and every datastore operation remain real.
        allow_any_instance_of(V2::Logic::Secrets::UpdateReceipt).to receive(:process).and_wrap_original do |original|
          interleavings += 1
          response = Rack::MockRequest.new(app).get("#{prefix}/guest/receipt/#{receipt_id}",
            'HTTP_ACCEPT' => 'application/json')
          expect(response.status).to eq(200), response.body
          first_value = JSON.parse(response.body).dig('details', 'secret_value')
          first_marker = Onetime::Receipt.load(receipt_id).secret_value_shown_at
          original.call
        end

        patch_memo("#{prefix}/receipt/#{receipt_id}")
        expect(last_response.status).to eq(200), last_response.body
        expect(interleavings).to eq(1)
        expect(first_value).to be_a(String)
        expect(first_value).not_to be_empty
        expect(first_marker).to be_positive
        stored = Onetime::Receipt.load(receipt_id)
        expect(stored.secret_value_shown_at).to eq(first_marker)
        expect(stored.memo).to eq('mounted concurrent memo')
        expect(JSON.parse(last_response.body).dig('record', 'memo')).to eq('mounted concurrent memo')

        get "#{prefix}/guest/receipt/#{receipt_id}", {}, { 'HTTP_ACCEPT' => 'application/json' }
        expect(last_response.status).to eq(200), last_response.body
        expect(JSON.parse(last_response.body).dig('details', 'secret_value')).to be_nil
      end

      # A receipt is filed in the organization its creator acted in
      # (Receipt#org_id) and shows in that organization's receipt listing.
      # A memo write needs api_access in that organization as well as in the
      # one the request names, so a refusal from the receipt's organization
      # does not depend on which organization the creator has selected.
      describe 'memo update of a receipt filed in an organization' do
        let(:acme) do
          owner = Onetime::Customer.create!(email: "memo-org-owner-#{SecureRandom.hex(8)}@example.com")
          Onetime::Organization.create!("Acme #{SecureRandom.hex(6)}", owner)
        end
        let(:own_workspace) { Onetime::Organization.create!("Own #{SecureRandom.hex(6)}", @receipt_customer) }
        let(:receipt_path) { "#{prefix}/receipt/#{receipt_id}" }

        context 'when the creator is a member with api_access there' do
          let!(:receipt_id) { file_receipt_in(acme, prefix) }

          it 'writes the memo whichever organization the request names' do
            act_in(acme)
            expect_memo_written(receipt_path, receipt_id, 'named the receipt organization')

            act_in(own_workspace)
            expect_memo_written(receipt_path, receipt_id, 'named another organization')
          end

          it 'refuses the memo after api_access is revoked there, whichever organization the request names' do
            expect_memo_written(receipt_path, receipt_id, 'before the revoke')
            revoked = Onetime::Operations::Memberships::EntitlementOverride.new(
              org: acme, customer: @receipt_customer, action: 'revoke', entitlement: 'api_access',
              actor: 'spec', dry_run: false,
            ).call
            expect(revoked.status).to eq(:revoked)

            act_in(acme)
            expect_memo_refused(receipt_path, receipt_id, kept: 'before the revoke')

            act_in(own_workspace)
            expect_memo_refused(receipt_path, receipt_id, kept: 'before the revoke')
          end

          it 'refuses the memo after the creator is removed from that organization' do
            expect_memo_written(receipt_path, receipt_id, 'before the removal')
            removed = Onetime::Operations::Memberships::Remove.new(
              org: acme, customer: @receipt_customer, actor: 'spec',
            ).call
            expect(removed.status).to eq(:success)

            act_in(nil)
            expect_memo_refused(receipt_path, receipt_id, kept: 'before the removal')

            act_in(own_workspace)
            expect_memo_refused(receipt_path, receipt_id, kept: 'before the removal')
          end
        end

        # The organization check runs only for the receipt's creator. Anyone
        # else gets the not-owner answer, a member of that organization or
        # not, and learns nothing about where the receipt is filed.
        it 'keeps the not-owner and not-found answers for a caller outside that organization' do
          owner_id        = acme.owner_id
          foreign_receipt = Onetime::Receipt.spawn_pair(owner_id, 3600, 'filed by the owner', org_id: acme.objid).first

          patch_memo("#{prefix}/receipt/#{foreign_receipt.identifier}", 'not the creator')
          expect(last_response.status).to eq(401), last_response.body
          expect(Onetime::Receipt.load(foreign_receipt.identifier).memo.to_s).to be_empty

          patch_memo("#{prefix}/receipt/#{'0' * 62}", 'no such receipt')
          expect(last_response.status).to eq(404), last_response.body
        end

        # Nothing to ask: the check in the organization the request names is
        # the only one.
        it 'writes the memo of a receipt with no organization, or whose organization is gone' do
          receipt = Onetime::Receipt.spawn_pair(@receipt_customer.objid, 3600, 'filed nowhere').first
          expect(receipt.org_id.to_s).to be_empty
          expect_memo_written("#{prefix}/receipt/#{receipt.identifier}", receipt.identifier, 'no organization')

          receipt.org_id = "gone#{SecureRandom.hex(8)}"
          receipt.save_fields(:org_id)
          expect(Onetime::Organization.load(receipt.org_id)).to be_nil
          expect_memo_written("#{prefix}/receipt/#{receipt.identifier}", receipt.identifier, 'organization gone')
        end
      end
    end
  end
end
