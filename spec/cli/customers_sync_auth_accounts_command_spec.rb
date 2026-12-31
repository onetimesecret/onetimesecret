# spec/cli/customers_sync_auth_accounts_command_spec.rb
#
# frozen_string_literal: true

require_relative 'cli_spec_helper'

require 'sequel'
require 'auth/database'
require 'onetime/auth_config'
require 'onetime/cli/customers/sync_auth_accounts_command'

# CLI-layer coverage for two rules of the sweep.
#
# A customer record whose account closure started and did not finish
# (Customer#closing?) is never given a new, live accounts row (#4819). The
# closed row used to keep the sweep off such a record; closure deletes the row
# now, so the record itself has to say so.
#
# An accounts row that exists already is linked to the customer with its
# address only when nothing says it may belong to somebody else. The others
# are reported, and --link-account links one of them on purpose.
#
# The fixture is the smallest one the rules need: in-memory accounts and
# account_identities tables, and customer doubles.
RSpec.describe 'customers sync-auth-accounts', type: :cli do
  let(:db) do
    Sequel.sqlite.tap do |db|
      db.create_table(:accounts) do
        primary_key :id
        String :email, null: false
        String :login
        String :external_id
        Integer :status_id, null: false
        Time :created_at
        Time :updated_at
      end
      db.create_table(:account_identities) do
        primary_key :id
        Integer :account_id, null: false
        String :provider, null: false
        String :uid, null: false
      end
    end
  end

  let(:migrating) { customer_double(email: 'simple-mode@example.com', extid: 'ur_migrating') }
  let(:interrupted) do
    customer_double(email: 'closed@example.com', extid: 'ur_interrupted', closing: true)
  end

  def customer_double(email:, extid:, closing: false)
    double(
      "Customer #{extid}",
      custid: email,
      email: email,
      extid: extid,
      anonymous?: false,
      global?: false,
      account_verified?: true,
      closing?: closing,
    )
  end

  before do
    allow(Onetime).to receive(:auth_config).and_return(double('auth config', full_enabled?: true))
    allow(Auth::Database).to receive(:connection).and_return(db)
    allow(Onetime::Customer).to receive(:instances)
      .and_return(double('instances', all: %w[objid-migrating objid-interrupted]))
    allow(Onetime::Customer).to receive(:load_multi)
      .with(%w[objid-migrating objid-interrupted])
      .and_return([migrating, interrupted])
  end

  it 'previews a row for the migrating customer and none for the interrupted closure' do
    output = run_cli_command_quietly('customers', 'sync-auth-accounts')

    expect(output[:stdout]).to include('DRY RUN MODE')
    expect(output[:stdout]).to include('Skipped (closing):   1')
    expect(output[:stdout]).to include('Created:             1')
    expect(db[:accounts].count).to eq(0)
    expect(last_exit_code).to eq(0)
  end

  it 'creates the migrating row under --run and never one for the interrupted closure' do
    output = run_cli_command_quietly('customers', 'sync-auth-accounts', '--run')

    expect(db[:accounts].select_map(:external_id)).to eq(['ur_migrating'])
    expect(db[:accounts].where(email: 'closed@example.com').count).to eq(0)
    expect(output[:stdout]).to include('Skipped (closing):   1')
    expect(output[:stdout]).to include('bin/ots customers finish-closures')
    expect(last_exit_code).to eq(0)
  end

  it 'names the skipped record under --verbose, with the address obscured' do
    output = run_cli_command_quietly('customers', 'sync-auth-accounts', '--verbose')

    expect(output[:stdout]).to include('Skipping interrupted closure: cl***@')
    expect(output[:stdout]).not_to include('closed@example.com')
  end

  describe 'an accounts row that has the address of a customer and does not name it' do
    let(:address) { 'owner@example.com' }
    let(:owner) { customer_double(email: address, extid: 'ur_owner') }
    let(:other) { customer_double(email: 'other@example.com', extid: 'ur_other') }
    let(:masked) { OT::Utils.obscure_email(address) }
    let(:records) { { address => owner, 'other@example.com' => other, 'simple-mode@example.com' => migrating } }

    before do
      sweep_over(owner)
      allow(Onetime::Customer).to receive(:find_by_email) { |email| records[email] }
      allow(Onetime::Customer).to receive(:find_by_extid) do |extid|
        records.values.find { |customer| customer.extid == extid }
      end
      allow(Onetime::ColonelAuditEvent).to receive(:record)
    end

    def sweep_over(*customers)
      objids = customers.map { |customer| "objid-#{customer.extid}" }
      allow(Onetime::Customer).to receive(:instances).and_return(double('instances', all: objids))
      allow(Onetime::Customer).to receive(:load_multi).with(objids).and_return(customers)
    end

    def account_row(external_id: nil, email: address, status_id: 2, providers: [])
      id = db[:accounts].insert(email: email, external_id: external_id, status_id: status_id)
      providers.each_with_index do |provider, index|
        db[:account_identities].insert(account_id: id, provider: provider, uid: "uid-#{index}")
      end
      id
    end

    def external_id_of(account_id)
      db[:accounts].where(id: account_id).get(:external_id)
    end

    def sync(*options)
      run_cli_command_quietly('customers', 'sync-auth-accounts', *options)[:stdout]
    end

    # The report of a row the sweep left alone: the same in the preview and
    # with --run, and never dependent on --verbose.
    def expect_left_for_review(account_id, providers:, reason:)
      before = external_id_of(account_id)

      [[], ['--run']].each do |options|
        stdout = sync(*options)

        expect(stdout).to include('Skipped (review):    1')
        expect(stdout).to include('Linked:              0')
        expect(stdout).to include('Created:             0')
        expect(stdout.lines.grep(/account #{account_id},/)).to contain_exactly(
          a_string_including('ur_owner', masked, "SSO: #{providers}", reason),
        )
        expect(stdout).to include('bin/ots customers diagnose <external_id>')
        expect(stdout).to include('bin/ots customers sync-auth-accounts --link-account <account_id> --run')
        expect(stdout).not_to include(address)
        expect(last_exit_code).to eq(0)
        expect(external_id_of(account_id)).to eq(before)
      end
      expect(db[:accounts].count).to eq(1)
    end

    [['no external_id', nil], ['an empty external_id', ''], ['the external_id of a customer that is gone', 'ur_gone']]
      .each do |label, external_id|
      it "leaves a row with an SSO identity and #{label} for review" do
        account_id = account_row(external_id: external_id, providers: %w[oidc google oidc])

        expect_left_for_review(account_id, providers: 'google, oidc', reason: 'it has an SSO identity')
      end

      next if external_id == 'ur_gone'

      it "links a row without an SSO identity and with #{label}" do
        account_id = account_row(external_id: external_id)

        preview = sync
        expect(preview).to include("Would link account #{account_id} → extid ur_owner")
        expect(preview).to include('Linked:              1')
        expect(preview).to include('Skipped (review):    0')
        expect(external_id_of(account_id)).to eq(external_id)

        expect(sync('--run')).to include('Linked:              1')
        expect(external_id_of(account_id)).to eq('ur_owner')
      end
    end

    it 'leaves a row that names another customer for review' do
      account_id = account_row(external_id: 'ur_other')

      expect_left_for_review(account_id, providers: 'none', reason: 'its external_id names another customer, ur_other')
    end

    # The customer the row names was removed while the row stayed, and the one
    # with the address now can be somebody else.
    it 'leaves a row that names a customer that is gone for review' do
      account_id = account_row(external_id: 'ur_gone')

      expect_left_for_review(account_id, providers: 'none', reason: 'its external_id names a customer that is gone, ur_gone')
    end

    it 'gives both reasons when both apply' do
      account_id = account_row(external_id: 'ur_other', providers: %w[oidc])

      expect_left_for_review(account_id, providers: 'oidc', reason: 'it has an SSO identity')
      expect(sync.lines.grep(/account #{account_id},/).first).to include('its external_id names another customer, ur_other')
    end

    it 'counts a row with an SSO identity that names its customer as existing' do
      account_row(external_id: 'ur_owner', providers: %w[oidc])

      expect(sync('--run')).to include('Skipped (existing):  1').and include('Skipped (review):    0')
    end

    it 'creates the missing rows of the other customers as before' do
      account_id = account_row(providers: %w[oidc])
      sweep_over(owner, migrating)

      expect(sync).to include('Created:             1').and include('Skipped (review):    1')
      expect(sync('--run')).to include('Created:             1').and include('Skipped (review):    1')
      expect(external_id_of(account_id)).to be_nil
      expect(db[:accounts].exclude(id: account_id).select_map(:external_id)).to eq(['ur_migrating'])
    end

    it 'does not print the review steps when there is no such row' do
      expect(sync).not_to include('--link-account')
    end

    describe '--link-account' do
      def expect_refused(*options, message:)
        rows   = db[:accounts].order(:id).all
        stdout = sync(*options, '--run')

        expect(stdout).to match(/^Error: .*#{message}/)
        expect(last_exit_code).to eq(1)
        expect(db[:accounts].order(:id).all).to eq(rows)
        expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
      end

      it 'shows the link and writes nothing without --run' do
        account_id = account_row(external_id: 'ur_other', providers: %w[oidc])

        stdout = sync('--link-account', account_id.to_s)

        expect(stdout).to include("Would link account #{account_id} → extid ur_owner")
        expect(stdout).to include(masked, 'SSO: oidc', 'ur_other')
        expect(stdout).to include('Nothing was written. Run the same command with --run to link it.')
        expect(stdout).not_to include(address)
        expect(external_id_of(account_id)).to eq('ur_other')
        expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
        expect(last_exit_code).to eq(0)
      end

      it 'links that one row under --run, with one audit event' do
        account_id = account_row(external_id: 'ur_gone', providers: %w[oidc])
        second     = account_row(email: 'other@example.com')
        sweep_over(owner, other, migrating)

        stdout = sync('--link-account', account_id.to_s, '--run')

        expect(stdout).to include("Linked account #{account_id} → extid ur_owner")
        expect(last_exit_code).to eq(0)
        expect(external_id_of(account_id)).to eq('ur_owner')
        expect(external_id_of(second)).to be_nil
        expect(db[:accounts].count).to eq(2)
        expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
          actor: 'cli',
          verb: 'customer.link_auth_account',
          target: 'ur_owner',
          result: :success,
          detail: { account_id: account_id, previous_external_id: 'ur_gone', sso_providers: %w[oidc] },
        )
      end

      it 'names the customer that loses the row' do
        account_id = account_row(external_id: 'ur_other')

        expect(sync('--link-account', account_id.to_s, '--run')).to include('ur_other')
        expect(external_id_of(account_id)).to eq('ur_owner')
      end

      # accounts.login is the objid of the customer external_id names
      # (backfill-logins); it selects rows without one.
      it 'clears the login of the customer the row named before' do
        account_id = account_row(external_id: 'ur_other')
        db[:accounts].where(id: account_id).update(login: 'objid-ur_other')

        sync('--link-account', account_id.to_s)
        expect(db[:accounts].where(id: account_id).get(:login)).to eq('objid-ur_other')

        expect(sync('--link-account', account_id.to_s, '--run')).to include('bin/ots customers backfill-logins')
        expect(db[:accounts].where(id: account_id).select_map([:external_id, :login])).to eq([['ur_owner', nil]])
      end

      it 'is what lets the sweep count the row as existing afterwards' do
        account_id = account_row(providers: %w[oidc])
        sync('--link-account', account_id.to_s, '--run')

        expect(sync('--run')).to include('Skipped (existing):  1').and include('Skipped (review):    0')
      end

      it 'says so when the row names the customer already' do
        account_id = account_row(external_id: 'ur_owner')

        expect(sync('--link-account', account_id.to_s, '--run')).to include('Nothing to do')
        expect(last_exit_code).to eq(0)
        expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
      end

      it 'refuses something that is not an account id' do
        ['ur_owner', '-1', '1.5', '99999999999999999999'].each do |value|
          expect_refused("--link-account=#{value}", message: 'id of a row in accounts')
        end
      end

      it 'refuses an id that has no row' do
        expect_refused('--link-account', '4711', message: 'no open account 4711')
      end

      it 'refuses a closed row' do
        account_id = account_row(status_id: 3)
        expect_refused('--link-account', account_id.to_s, message: "no open account #{account_id}")
      end

      it 'refuses when no customer has the address' do
        account_id = account_row(email: 'nobody@example.com')
        expect_refused('--link-account', account_id.to_s, message: 'no customer record has the address')
      end

      it 'refuses a customer the email index names for an address it does not have' do
        records['nobody@example.com'] = owner
        account_id                    = account_row(email: 'nobody@example.com')
        expect_refused('--link-account', account_id.to_s, message: 'no customer record has the address')
      end

      it 'refuses a customer whose closure did not finish' do
        records['closed@example.com'] = interrupted
        account_id                    = account_row(email: 'closed@example.com')
        expect_refused('--link-account', account_id.to_s, message: 'ur_interrupted .* finish-closures')
      end

      it 'refuses a customer another row names, an open one or a closed one' do
        account_id = account_row
        [1, 3].each do |status_id|
          holder = account_row(email: 'elsewhere@example.com', external_id: 'ur_owner', status_id: status_id)
          expect_refused('--link-account', account_id.to_s, message: "ur_owner .* account #{holder}")
          db[:accounts].where(id: holder).delete
        end
      end
    end
  end
end
