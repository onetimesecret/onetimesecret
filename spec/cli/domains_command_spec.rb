# spec/cli/domains_command_spec.rb
#
# frozen_string_literal: true

require_relative 'cli_spec_helper'

RSpec.describe 'Domains Command', type: :cli do
  let(:organization) do
    owner = double('Owner', email: 'owner@example.com')
    double('Organization',
      org_id: 'org123',
      objid: 'org123',
      extid: 'on123abc',
      display_name: 'Test Org',
      list_domains: ['example.com'],
      add_domain: true,
      remove_domain: true,
      owner: owner,
      member_count: 5
    )
  end

  let(:domain) do
    double('Domain',
      domainid: 'example.com',
      domain_name: 'example.com',
      display_domain: 'example.com',
      base_domain: 'example.com',
      subdomain: nil,
      tld: 'com',
      sld: 'example',
      trd: nil,
      org_id: 'org123',
      verified: 'true',
      ownership_verified: 'true',
      verification_state: 'verified',
      resolving: 'false',
      status: 'active',
      txt_validation_host: '_onetimesecret.example.com',
      txt_validation_value: 'v=lettermint',
      validation_record: 'TXT',
      vhost: 'example.com',
      parse_vhost: { 'host' => 'example.com' },
      allow_public_homepage?: false,
      allow_public_api?: false,
      apex?: true,
      objid: 'obj123',
      extid: 'ext123',
      dbkey: 'domain:example.com',
      updated: Time.now.to_i,
      created: Time.now.to_i,
      save: true,
      primary_organization: organization,
      certificate_issuance_failure: nil,
      certificate_issuance_failure!: nil,
      'updated=': nil,
      'org_id=': nil
    )
  end

  before do
    allow(Onetime::CustomDomain).to receive_message_chain(:instances, :all).and_return([domain.domainid])
    allow(Onetime::CustomDomain).to receive(:find_by_identifier).and_return(domain)
    allow(Onetime::Organization).to receive(:load).and_return(organization)
  end

  describe 'without subcommand' do
    it 'lists all domains by default' do
      output = run_cli_command_quietly('domains')
      expect(output[:stdout]).to include('custom domains')
    end

    # The landing usage block is the operator's map of the surface, so it is
    # pinned EXACTLY: a verb that is added or removed must show up here. #4717
    # PR 3 removes `migrate-sso` (BulkSsoMigration): install-level to
    # domain-level SSO migration is not a supported operator workflow, and the
    # tool archived personal workspaces on the customer's behalf.
    it 'prints exactly the registered domain verbs, with no migrate-sso' do
      output = run_cli_command_quietly('domains')

      usage_verbs = output[:stdout].scan(/^  bin\/ots domains (\S+)/).flatten
      expect(usage_verbs).to eq(%w[list info create verify probe transfer strategy remove orphaned shared-senders repair doctor inspect-vhost backfill-ascii-index resolve-collisions])
      expect(output[:stdout]).not_to include('migrate-sso')
    end
  end

  describe 'inspect-vhost subcommand' do
    it 'accepts the event ID from the audit list and refuses an existing host', :datastore do
      data = { 'incoming_address' => domain.display_domain, 'id' => 741 }
      event = Onetime::Operations::Domains::InspectVhost.record_lease_loss(domain, approximated_status: 200, data: data)
      list = run_cli_command_quietly('audit', 'list', '--verb', 'domain.vhost_lease_lost', '--format', 'json')
      row = JSON.parse(list[:stdout]).find { |entry| entry['id'] == event['id'] }
      expect(row.dig('detail', 'vhost_id')).to eq(741)

      expect(Onetime::DomainValidation::ApproximatedClient).not_to receive(:get_vhost_by_incoming_address)
      output = run_cli_command_quietly('domains', 'inspect-vhost', row['id'])
      expect(output[:stdout]).to include('unconfirmed_creation')
      expect(last_exit_code).to eq(1)
    end

    it 'reports a single event and leaves the decision to the operator' do
      op = instance_double(Onetime::Operations::Domains::InspectVhost, call: :manual_review)
      allow(Onetime::Operations::Domains::InspectVhost).to receive(:new).with(event_id: 'receipt').and_return(op)
      allow(Onetime::ColonelAuditEvent).to receive(:record_access)

      output = run_cli_command_quietly('domains', 'inspect-vhost', 'receipt')
      expect(output[:stdout]).to include('manual_review', 'No virtual host was changed')
      expect(Onetime::ColonelAuditEvent).to have_received(:record_access).with(hash_including(target: 'receipt'))
    end

    it 'reports an unknown event without querying the provider' do
      # The full application loads this separate namespace too.
      stub_const('Onetime::Operations::Chores', Module.new)
      allow(Onetime::ColonelAuditEvent).to receive_messages(recent_security: [], record_access: nil)
      expect(Onetime::DomainValidation::ApproximatedClient).not_to receive(:get_vhost_by_incoming_address)

      output = run_cli_command_quietly('domains', 'inspect-vhost', 'unknown')
      expect(output[:stdout]).to include('unknown_event')
    end
  end

  describe 'info subcommand' do
    # info reads the domain's HomepageConfig to print any homepage network
    # rules; no rules (nil config) prints nothing extra.
    before do
      allow(domain).to receive(:identifier).and_return('example.com')
      allow(Onetime::CustomDomain::HomepageConfig).to receive(:find_by_domain_id).and_return(nil)
    end

    it 'requires a domain name' do
      output = run_cli_command_quietly('domains', 'info')
      expect(output[:stderr]).to include('was called with no arguments')
    end

    it 'displays domain information' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)

      output = run_cli_command_quietly('domains', 'info', 'example.com')
      expect(output[:stdout]).to include('Domain Information')
      expect(output[:stdout]).to include('example.com')
      expect(output[:stdout]).not_to include('Homepage Allowed CIDRs')
    end

    it 'lists homepage network rules when the domain has any' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      homepage_config = instance_double(
        Onetime::CustomDomain::HomepageConfig,
        network_restricted?: true,
        allowed_cidrs: ['10.0.0.0/8', '2001:db8::/32'],
        allowed_cidrs_corrupt?: false,
        denied_cidrs: [],
        denied_cidrs_corrupt?: false,
      )
      allow(Onetime::CustomDomain::HomepageConfig).to receive(:find_by_domain_id)
        .with('example.com').and_return(homepage_config)

      output = run_cli_command_quietly('domains', 'info', 'example.com')
      expect(output[:stdout]).to include('Homepage Allowed CIDRs: 10.0.0.0/8, 2001:db8::/32')
      expect(output[:stdout]).to include('Homepage Denied CIDRs:  (none)')
    end

    # An unreadable list reads back as [] but denies every visitor, so it
    # must not print as "(any)".
    it 'says when a stored list is unreadable' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      homepage_config = instance_double(
        Onetime::CustomDomain::HomepageConfig,
        network_restricted?: true,
        allowed_cidrs: [],
        allowed_cidrs_corrupt?: true,
        denied_cidrs: [],
        denied_cidrs_corrupt?: false,
      )
      allow(Onetime::CustomDomain::HomepageConfig).to receive(:find_by_domain_id)
        .with('example.com').and_return(homepage_config)

      output = run_cli_command_quietly('domains', 'info', 'example.com')
      expect(output[:stdout]).to include('Homepage Allowed CIDRs: (unreadable: every visitor is denied)')
      expect(output[:stdout]).to include('Homepage Denied CIDRs:  (none)')
    end

    it 'shows a TXT record name that has no A-label form without failing' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      allow(domain).to receive(:validation_record)
        .and_raise(Onetime::DomainValidation::AsciiHostname::ConversionError, 'does not fit the DNS name limits')

      output = run_cli_command_quietly('domains', 'info', 'example.com')

      expect(output[:stdout]).to include('Validation Record:    (no A-label form: does not fit the DNS name limits)')
    end

    # Issue #4969: info showed nothing of a failed issuance.
    it 'says when no certificate issuance failure is current' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)

      output = run_cli_command_quietly('domains', 'info', 'example.com')

      expect(output[:stdout]).to include('Certificate Issuance:', 'Last Failure:         none current')
    end

    it 'shows a current certificate issuance failure with the CA error' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      allow(domain).to receive(:certificate_issuance_failure!).with(detail: true).and_return(
        failed_at: 1_800_000_000, reason: 'caa', renewal: false, failures: 2,
        error: 'urn:ietf:params:acme:error:caa: CAA record forbids issuance',
        issuers: '[acme-v02.api.letsencrypt.org-directory]',
      )

      output = run_cli_command_quietly('domains', 'info', 'example.com')

      expect(output[:stdout]).to include(
        '(issuance)',
        'Reason:               caa',
        'Failures:             2',
        'Issuers:              [acme-v02.api.letsencrypt.org-directory]',
        'CA Error:             urn:ietf:params:acme:error:caa: CAA record forbids issuance',
      )
    end

    it 'says the failure could not be read instead of "none current"' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      allow(domain).to receive(:certificate_issuance_failure!).and_raise(Redis::CannotConnectError)
      allow(OT).to receive(:le)

      output = run_cli_command_quietly('domains', 'info', 'example.com')

      expect(output[:stdout]).to include(
        'Last Failure:         unavailable (could not read the issuance record: Redis::CannotConnectError)',
      )
      expect(output[:stdout]).not_to include('none current')
    end

    it 'handles non-existent domain' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).with('notfound.com').and_return(nil)
      allow(Onetime::CustomDomain).to receive(:find_by_extid).with('notfound.com').and_return(nil)
      allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('notfound.com').and_return(nil)

      output = run_cli_command_quietly('domains', 'info', 'notfound.com')
      expect(output[:stdout]).to include('not found')
    end
  end

  # CustomDomain.parse and create! refuse some names, and report datastore
  # failures, with an Onetime::Problem. The command shows its message and
  # exits 1 like any other refusal instead of letting it escape.
  describe 'create subcommand' do
    let(:create_op) { double('DomainsCreate') }
    let(:ok_check) do
      Onetime::Operations::Domains::Create::Check.new(
        status: :ok, display_domain: 'shop.example.com', message: nil, claims_orphan: false,
      )
    end

    before do
      allow(Onetime::Organization).to receive(:find_by_extid).and_return(organization)
      allow(Onetime::Operations::Domains::Create).to receive(:new).and_return(create_op)
    end

    it 'shows a refusal raised while validating and exits 1' do
      allow(create_op).to receive(:validate).and_raise(Onetime::Problem, 'Domain too deep (max: 10)')

      output = run_cli_command_quietly('domains', 'create', 'a.b.c.d.e.f.g.h.i.j.example.com', '--org', 'on_org', '--yes')

      expect([output[:stdout], last_exit_code]).to match([include('Error: Domain too deep (max: 10)'), 1])
    end

    context 'when the name belongs to an orphaned record' do
      let(:report) do
        Onetime::Operations::Domains::AdoptionReport.new(
          extid: 'cdorphan', txt_record: '_onetime-challenge-abc1234.shop.example.com',
          txt_value: 'f' * 32, configs: %w[homepage sso], brand_keys: 3, logo: false, icon: true, receipts: 12,
        )
      end
      let(:adopted) do
        Onetime::Operations::Domains::Create::Result.new(
          status: :created, domain: nil, domain_id: 'obj-orphan', extid: 'cdorphan',
          display_domain: 'shop.example.com', message: nil, claims_orphan: true,
          adoption: report,
        )
      end

      before do
        allow(organization).to receive(:extid).and_return('on_org')
        allow(create_op).to receive_messages(validate: ok_check.with(claims_orphan: true), call: adopted)
      end

      it 'reports the adoption, the reset and the state the record kept' do
        output = run_cli_command_quietly('domains', 'create', 'shop.example.com', '--org', 'on_org', '--yes')

        expect([output[:stdout], last_exit_code]).to match([
          include('Adopted a previously orphaned record')
            .and(include("Ownership verification reset; new TXT value _onetime-challenge-abc1234.shop.example.com = #{'f' * 32}"))
            .and(include('Kept from the earlier owner: configs: homepage, sso; brand (3 fields); icon; 12 receipts')),
          0,
        ])
      end

      it 'says before the prompt that the adoption resets verification' do
        allow($stdin).to receive(:gets).and_return("n\n")

        output = run_cli_command_quietly('domains', 'create', 'shop.example.com', '--org', 'on_org')

        expect(output[:stdout]).to include('adopts an existing ORPHANED record; its ownership verification is reset')
      end

      it 'puts the report in the --json output' do
        output = run_cli_command_quietly('domains', 'create', 'shop.example.com', '--org', 'on_org', '--yes', '--json')

        expect(JSON.parse(output[:stdout])['adoption'])
          .to include('verification_reset' => true, 'txt_validation_value' => 'f' * 32,
            'kept' => include('configs' => %w[homepage sso], 'receipts' => 12))
      end
    end

    it 'shows a datastore failure raised while creating and exits 1' do
      allow(create_op).to receive(:validate).and_return(ok_check)
      allow(create_op).to receive(:call).and_raise(
        Onetime::TemporarilyUnavailable.new('The domain could not be added right now. Please try again shortly.', reason: :datastore),
      )

      output = run_cli_command_quietly('domains', 'create', 'shop.example.com', '--org', 'on_org', '--yes', '--json')

      expect([JSON.parse(output[:stdout].lines.last), last_exit_code])
        .to eq([{ 'error' => 'The domain could not be added right now. Please try again shortly.' }, 1])
    end
  end

  describe 'transfer subcommand' do
    # The transfer verb now delegates to Onetime::Operations::Domains::Transfer
    # (the single toolbox impl the colonel endpoint also calls). The CLI owns
    # only resolution, confirmation/dry-run, and output — so the op is stubbed
    # and the command's own contract (statuses, exit codes, --json) is asserted.
    def transfer_result(status:, dry_run: false, from_org_id: 'org123', adoption: nil)
      double('TransferResult',
        status: status, domain_id: 'example.com', extid: 'ext123',
        display_domain: 'example.com', from_org_id: from_org_id, from_org_name: 'Old Org',
        to_org_id: 'org456', to_org_name: 'New Org', dry_run: dry_run, adoption: adoption)
    end

    def stub_transfer(result)
      op = double('Transfer', call: result)
      allow(Onetime::Operations::Domains::Transfer).to receive(:new).and_return(op)
      op
    end

    before do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      allow(Onetime::Organization).to receive(:find_by_extid).and_return(organization)
    end

    it 'requires a domain name' do
      output = run_cli_command_quietly('domains', 'transfer')
      expect(output[:stderr]).to include('was called with no arguments')
    end

    it 'requires --to-org option' do
      output = run_cli_command_quietly('domains', 'transfer', 'example.com')
      expect(output[:stderr]).to include('missing keyword: :to_org')
    end

    it 'transfers domain between organizations with --yes' do
      stub_transfer(transfer_result(status: :transferred))

      output = run_cli_command_quietly('domains', 'transfer', 'example.com', '--to-org', 'org456', '--yes')
      expect(output[:stdout]).to include('Transfer complete')
      expect(last_exit_code).to eq(0)
    end

    it 'emits the Result shape with --yes --json' do
      stub_transfer(transfer_result(status: :transferred))

      output  = run_cli_command_quietly('domains', 'transfer', 'example.com', '--to-org', 'org456', '--yes', '--json')
      payload = JSON.parse(output[:stdout])
      expect(payload['status']).to eq('transferred')
      expect(payload['to_org_id']).to eq('org456')
      expect(last_exit_code).to eq(0)
    end

    it 'is a dry run by default, never prompting, and --json emits the plan' do
      stub_transfer(transfer_result(status: :planned, dry_run: true))
      allow($stdin).to receive(:gets).and_return("y\n")

      output = run_cli_command_quietly('domains', 'transfer', 'example.com', '--to-org', 'org456', '--json')
      expect($stdin).not_to have_received(:gets)
      expect(JSON.parse(output[:stdout])).to include('status' => 'planned', 'dry_run' => true)
      expect(last_exit_code).to eq(0)
    end

    it 'refuses --apply with --dry-run before calling the op' do
      allow(Onetime::Operations::Domains::Transfer).to receive(:new)

      output = run_cli_command_quietly('domains', 'transfer', 'example.com', '--to-org', 'org456', '--apply', '--dry-run')
      expect(output[:stdout]).to include('contradictory')
      expect(Onetime::Operations::Domains::Transfer).not_to have_received(:new)
      expect(last_exit_code).to eq(1)
    end

    it 'keeps a raised apply failure machine-readable under --json' do
      op = double('Transfer')
      allow(op).to receive(:call).and_raise(StandardError, 'datastore unavailable')
      allow(Onetime::Operations::Domains::Transfer).to receive(:new).and_return(op)

      output = run_cli_command_quietly('domains', 'transfer', 'example.com', '--to-org', 'org456', '--yes', '--json')
      expect(JSON.parse(output[:stdout])['error']).to include('datastore unavailable')
      expect(last_exit_code).to eq(1)
    end

    it 'exits 1 on an ownership :mismatch' do
      stub_transfer(transfer_result(status: :mismatch))

      output = run_cli_command_quietly('domains', 'transfer', 'example.com', '--to-org', 'org456', '--yes')
      expect(output[:stdout]).to include('does not match')
      expect(last_exit_code).to eq(1)
    end

    it '--dry-run previews without mutating' do
      stub_transfer(transfer_result(status: :planned, dry_run: true))

      output = run_cli_command_quietly('domains', 'transfer', 'example.com', '--to-org', 'org456', '--dry-run')
      expect(output[:stdout]).to include('DRY RUN — nothing was written')
      expect(output[:stdout]).to include('Re-run with --apply to transfer.')
      expect(last_exit_code).to eq(0)
    end

    it 'reports the adoption and the reset for a transfer from orphaned' do
      report = Onetime::Operations::Domains::AdoptionReport.new(
        extid: 'ext123', txt_record: '_onetime-challenge-abc1234.example.com', txt_value: 'e' * 32,
        configs: [], brand_keys: 0, logo: false, icon: false, receipts: 0,
      )
      stub_transfer(transfer_result(status: :transferred, from_org_id: '', adoption: report))

      output = run_cli_command_quietly('domains', 'transfer', 'example.com', '--to-org', 'org456', '--yes')

      expect([output[:stdout], last_exit_code]).to match([
        include("Ownership verification reset; new TXT value _onetime-challenge-abc1234.example.com = #{'e' * 32}")
          .and(include('Kept from the earlier owner: nothing'))
          .and(include('Transfer complete')),
        0,
      ])
    end

    it 'is reachable through the reassign alias' do
      stub_transfer(transfer_result(status: :transferred))

      output = run_cli_command_quietly('domains', 'reassign', 'example.com', '--to-org', 'org456', '--yes')
      expect(output[:stdout]).to include('Transfer complete')
      expect(last_exit_code).to eq(0)
    end
  end

  describe 'remove subcommand' do
    def remove_result(status:, dry_run:, sender_cleanup: dry_run ? nil : :deleted, vhost_kept: false)
      double('RemoveResult',
        status: status, domain_id: 'example.com', extid: 'ext123',
        display_domain: 'example.com', org_id: 'org123', org_name: 'Test Org',
        dry_run: dry_run, sender_cleanup: sender_cleanup, vhost_kept: vhost_kept)
    end

    before do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
    end

    it 'requires a domain name' do
      output = run_cli_command_quietly('domains', 'remove')
      expect(output[:stderr]).to include('was called with no arguments')
    end

    it 'is a dry run by default: one op call, the plan, no prompt' do
      op = double('Remove', call: remove_result(status: :planned, dry_run: true))
      allow(Onetime::Operations::Domains::Remove).to receive(:new).and_return(op)
      allow($stdin).to receive(:gets).and_return("y\n")

      output = run_cli_command_quietly('domains', 'remove', 'example.com')
      expect(Onetime::Operations::Domains::Remove).to have_received(:new).once
        .with(hash_including(dry_run: true))
      expect($stdin).not_to have_received(:gets)
      expect(output[:stdout]).to include('DRY RUN — nothing was written')
      expect(output[:stdout]).to include('Removal Details')
      expect(output[:stdout]).to include('Re-run with --apply to remove.')
      expect(output[:stdout]).not_to include('Removal complete')
      expect(last_exit_code).to eq(0)
    end

    it '--apply removes without prompting' do
      op = double('Remove', call: remove_result(status: :removed, dry_run: false))
      allow(Onetime::Operations::Domains::Remove).to receive(:new).and_return(op)

      output = run_cli_command_quietly('domains', 'remove', 'example.com', '--apply')
      expect(output[:stdout]).to include('Removal complete')
      expect(last_exit_code).to eq(0)
    end

    it '--dry-run previews and never applies' do
      op = double('Remove', call: remove_result(status: :planned, dry_run: true))
      allow(Onetime::Operations::Domains::Remove).to receive(:new).and_return(op)

      output = run_cli_command_quietly('domains', 'remove', 'example.com', '--dry-run')
      expect(output[:stdout]).to include('DRY RUN — nothing was written')
      expect(last_exit_code).to eq(0)
    end

    it 'refuses --apply with --dry-run before calling the op' do
      allow(Onetime::Operations::Domains::Remove).to receive(:new)

      output = run_cli_command_quietly('domains', 'remove', 'example.com', '--apply', '--dry-run')
      expect(output[:stdout]).to include('contradictory')
      expect(Onetime::Operations::Domains::Remove).not_to have_received(:new)
      expect(last_exit_code).to eq(1)
    end

    it 'emits the plan under a bare --json' do
      op = double('Remove', call: remove_result(status: :planned, dry_run: true))
      allow(Onetime::Operations::Domains::Remove).to receive(:new).and_return(op)

      output = run_cli_command_quietly('domains', 'remove', 'example.com', '--json')
      expect(JSON.parse(output[:stdout])).to include('status' => 'planned')
      expect(last_exit_code).to eq(0)
    end

    it 'keeps a raised apply failure machine-readable under --json' do
      op = double('Remove')
      allow(op).to receive(:call).and_raise(StandardError, 'datastore unavailable')
      allow(Onetime::Operations::Domains::Remove).to receive(:new).and_return(op)

      output = run_cli_command_quietly('domains', 'remove', 'example.com', '--apply', '--json')
      expect(JSON.parse(output[:stdout])['error']).to include('datastore unavailable')
      expect(last_exit_code).to eq(1)
    end

    it 'reports the sender cleanup outcome of an apply' do
      op = double('Remove', call: remove_result(status: :removed, dry_run: false))
      allow(Onetime::Operations::Domains::Remove).to receive(:new).and_return(op)

      output = run_cli_command_quietly('domains', 'remove', 'example.com', '--apply')
      expect(output[:stdout]).to include('Sender identity:      deleted')
      expect(output[:stdout]).to include('Removal complete')
      expect(last_exit_code).to eq(0)
    end

    it 'does not report completion and exits 1 when the sender cleanup failed' do
      op = double('Remove', call: remove_result(status: :removed, dry_run: false, sender_cleanup: :failed))
      allow(Onetime::Operations::Domains::Remove).to receive(:new).and_return(op)

      output = run_cli_command_quietly('domains', 'remove', 'example.com', '--apply')
      expect(output[:stdout]).to include('Removed example.com (ext123)')
      expect(output[:stdout]).to include('Sender identity:      failed')
      expect(output[:stdout]).to include('provider sender identity may remain')
      expect(output[:stdout]).not_to include('Removal complete')
      expect(last_exit_code).to eq(1)
    end

    it 'emits sender_cleanup under --json and exits 1 when it failed' do
      op = double('Remove', call: remove_result(status: :removed, dry_run: false, sender_cleanup: :failed))
      allow(Onetime::Operations::Domains::Remove).to receive(:new).and_return(op)

      output = run_cli_command_quietly('domains', 'remove', 'example.com', '--apply', '--json')
      payload = JSON.parse(output[:stdout])
      expect(payload['status']).to eq('removed')
      expect(payload['sender_cleanup']).to eq('failed')
      expect(last_exit_code).to eq(1)
    end

    it 'emits sender_cleanup under --json and exits 0 when it succeeded' do
      op = double('Remove', call: remove_result(status: :removed, dry_run: false))
      allow(Onetime::Operations::Domains::Remove).to receive(:new).and_return(op)

      output = run_cli_command_quietly('domains', 'remove', 'example.com', '--apply', '--json')
      expect(JSON.parse(output[:stdout])['sender_cleanup']).to eq('deleted')
      expect(last_exit_code).to eq(0)
    end

    it 'emits a null sender_cleanup for a --dry-run under --json' do
      op = double('Remove', call: remove_result(status: :planned, dry_run: true))
      allow(Onetime::Operations::Domains::Remove).to receive(:new).and_return(op)

      output = run_cli_command_quietly('domains', 'remove', 'example.com', '--dry-run', '--json')
      payload = JSON.parse(output[:stdout])
      expect(payload).to include('status' => 'planned', 'sender_cleanup' => nil)
      expect(last_exit_code).to eq(0)
    end

    # The virtual host is keyed by the name, and another record has it.
    {
      'a dry run' => [:planned, true, []],
      'an apply' => [:removed, false, ['--apply']],
    }.each do |label, (status, dry_run, flags)|
      it "says in #{label} that the virtual host stays for another record of the name" do
        op = double('Remove', call: remove_result(status: status, dry_run: dry_run, vhost_kept: true))
        allow(Onetime::Operations::Domains::Remove).to receive(:new).and_return(op)

        text = run_cli_command_quietly('domains', 'remove', 'example.com', *flags)[:stdout]
        json = run_cli_command_quietly('domains', 'remove', 'example.com', *flags, '--json')[:stdout]
        expect(text).to include('Virtual host:         kept, another record has this name')
        expect(JSON.parse(json)['vhost_kept']).to be(true)
      end

      it "does not mention the virtual host in #{label} otherwise" do
        op = double('Remove', call: remove_result(status: status, dry_run: dry_run))
        allow(Onetime::Operations::Domains::Remove).to receive(:new).and_return(op)

        expect(run_cli_command_quietly('domains', 'remove', 'example.com', *flags)[:stdout]).not_to include('Virtual host')
      end
    end

    it 'ignores a piped confirmation: the bare run stays a dry run and exits 0' do
      op = double('Remove', call: remove_result(status: :planned, dry_run: true))
      allow(Onetime::Operations::Domains::Remove).to receive(:new).and_return(op)
      allow($stdin).to receive(:gets).and_return("y\n")

      run_cli_command_quietly('domains', 'remove', 'example.com')
      expect(Onetime::Operations::Domains::Remove).to have_received(:new).once
        .with(hash_including(dry_run: true))
      expect(last_exit_code).to eq(0)
    end
  end

  describe 'verify subcommand' do
    def verify_result(ssl_ready: true, is_resolving: true)
      double('VerifyResult',
        domain: domain, success?: true, dns_validated: true, dns_indeterminate: false, dns_outcome: :validated,
        dns_message: 'TXT record validated', confirmation_expired: false, ssl_ready: ssl_ready,
        is_resolving: is_resolving, previous_state: :pending, current_state: :verified,
        changed?: true, persisted: true, error: nil, skipped: false, tls_probe_skipped: false,
        vhost_check_skipped: false,
        to_h: {
          current_state: :verified, dns_validated: true,
          ssl_ready: ssl_ready, is_resolving: is_resolving,
        })
    end

    # What VerifyDomain answers for a record with no organization: nothing
    # checked, nothing written.
    def skipped_result
      Onetime::Operations::VerifyDomain::Result.new(
        domain: domain, previous_state: :pending, current_state: :pending, dns_validated: false,
        ssl_ready: nil, is_resolving: nil, persisted: false, error: nil, skipped: true
      )
    end

    it 'errors without a domain or --all' do
      output = run_cli_command_quietly('domains', 'verify')
      expect(output[:stdout]).to include('Provide a domain name or use --all')
      expect(last_exit_code).to eq(1)
    end

    it 'verifies a single domain through the ADMIN op (audited)' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      op = double('AdminVerify', call: verify_result)
      expect(Onetime::Operations::AdminVerifyDomain).to receive(:new)
        .with(hash_including(domain: domain, persist: true)).and_return(op)

      output = run_cli_command_quietly('domains', 'verify', 'example.com')
      expect(output[:stdout]).to include('Domain Verification: example.com')
      expect(output[:stdout]).to include('DNS Validated:    yes')
      expect(last_exit_code).to eq(0)
    end

    it 'renders unknown SSL and resolving results without reporting failures' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      op = double('AdminVerify', call: verify_result(ssl_ready: nil, is_resolving: nil))
      allow(Onetime::Operations::AdminVerifyDomain).to receive(:new).and_return(op)

      output = run_cli_command_quietly('domains', 'verify', 'example.com')

      expect(output[:stdout]).to include('SSL Ready:        unknown')
      expect(output[:stdout]).to include('Is Resolving:     unknown')
      expect(output[:stdout].scan('Status: UNKNOWN').size).to eq(2)
      expect(last_exit_code).to eq(0)
    end

    it 'prints the A-label TXT record name for the dig command' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      allow(domain).to receive(:validation_record).and_return('_onetime-challenge-abc1234.xn--bcher-kva.example.com')
      allow(Onetime::Operations::AdminVerifyDomain).to receive(:new).and_return(double('AdminVerify', call: verify_result))

      output = run_cli_command_quietly('domains', 'verify', 'example.com')

      expect(output[:stdout]).to include(
        'Expected: TXT record at _onetime-challenge-abc1234.xn--bcher-kva.example.com',
        'dig TXT _onetime-challenge-abc1234.xn--bcher-kva.example.com +short',
      )
    end

    it 'reports a TXT record name that has no A-label form instead of a dig command' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      allow(domain).to receive(:validation_record)
        .and_raise(Onetime::DomainValidation::AsciiHostname::ConversionError, 'does not fit the DNS name limits')
      allow(Onetime::Operations::AdminVerifyDomain).to receive(:new).and_return(double('AdminVerify', call: verify_result))

      output = run_cli_command_quietly('domains', 'verify', 'example.com')

      expect(output[:stdout]).to include('TXT record name has no A-label form (does not fit the DNS name limits)')
      expect(output[:stdout]).not_to include('dig TXT')
      expect(last_exit_code).to eq(0)
    end

    # Issue #4969: the TLS probe starts a new ACME order while no certificate
    # exists, and verify read a failed issuance as SSL UNKNOWN.
    context 'when certificate issuance has a current failure' do
      let(:failure) do
        { failed_at: 1_800_000_000, reason: 'caa', renewal: false, failures: 2,
          error: 'urn:ietf:params:acme:error:caa: CAA record forbids issuance',
          issuers: '[acme-v02.api.letsencrypt.org-directory]' }
      end

      before do
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
        allow(domain).to receive(:certificate_issuance_failure!).with(detail: true).and_return(failure)
      end

      it 'asks the op to leave the TLS probe out, and reports the failure' do
        result = verify_result(ssl_ready: false)
        allow(result).to receive(:tls_probe_skipped).and_return(true)
        expect(Onetime::Operations::AdminVerifyDomain).to receive(:new)
          .with(hash_including(skip_tls_probe_on_failure: true)).and_return(double('AdminVerify', call: result))

        output = run_cli_command_quietly('domains', 'verify', 'example.com')

        expect(output[:stdout]).to include(
          'SSL Ready:        no (issuance failed)',
          'SSL Detail:       issuance failed: caa, 2 attempts, last at 2027-01-15 08:00:00 UTC',
          'CA Error:         urn:ietf:params:acme:error:caa: CAA record forbids issuance',
          'TLS Probe:        skipped (would start a new ACME order); --probe-tls runs it',
          'Status: FAILED (issuance failed: caa',
        )
        expect(last_exit_code).to eq(0)
      end

      it 'reports a skipped probe even if reading the failure details fails' do
        result = verify_result(ssl_ready: false)
        allow(result).to receive(:tls_probe_skipped).and_return(true)
        allow(domain).to receive(:certificate_issuance_failure!).and_raise(Redis::CannotConnectError)
        allow(OT).to receive(:le)
        allow(Onetime::Operations::AdminVerifyDomain).to receive(:new)
          .and_return(instance_double(Onetime::Operations::AdminVerifyDomain, call: result))

        output = run_cli_command_quietly('domains', 'verify', 'example.com')

        expect(output[:stdout]).to include(
          'SSL Ready:        no (issuance failed)',
          'SSL Detail:       unavailable (could not read the issuance record)',
          'TLS Probe:        skipped',
          'Status: FAILED (unavailable',
        )
      end

      it 'says in JSON that the failure could not be read' do
        result = verify_result(ssl_ready: false)
        allow(result).to receive(:tls_probe_skipped).and_return(true)
        allow(domain).to receive(:certificate_issuance_failure!).and_raise(Redis::CannotConnectError)
        allow(OT).to receive(:le)
        allow(Onetime::Operations::AdminVerifyDomain).to receive(:new)
          .and_return(instance_double(Onetime::Operations::AdminVerifyDomain, call: result))

        payload = JSON.parse(run_cli_command_quietly('domains', 'verify', 'example.com', '--json')[:stdout])

        expect(payload).to include(
          'ssl_issuance_failed' => true,
          'certificate_issuance_failure' => nil,
          'certificate_issuance_failure_unreadable' => true,
        )
      end

      { nil => %w[unknown UNKNOWN], false => %w[no PENDING], true => %w[yes PASS] }.each do |ready, (label, status)|
        it "keeps the TLS probe result #{label} after a failed renewal" do
          allow(domain).to receive(:certificate_issuance_failure!).with(detail: true).and_return(failure.merge(renewal: true))
          allow(Onetime::Operations::AdminVerifyDomain).to receive(:new)
            .and_return(instance_double(Onetime::Operations::AdminVerifyDomain, call: verify_result(ssl_ready: ready)))

          output = run_cli_command_quietly('domains', 'verify', 'example.com')

          expect(output[:stdout]).to include(
            "SSL Ready:        #{label}\n",
            'SSL Detail:       renewal failed: caa',
            "3. SSL Certificate:\n   Status: #{status}",
          )
        end

        it "keeps ssl_ready #{ready.inspect} in JSON after a failed renewal" do
          allow(domain).to receive(:certificate_issuance_failure!).with(detail: true).and_return(failure.merge(renewal: true))
          allow(Onetime::Operations::AdminVerifyDomain).to receive(:new)
            .and_return(instance_double(Onetime::Operations::AdminVerifyDomain, call: verify_result(ssl_ready: ready)))

          payload = JSON.parse(run_cli_command_quietly('domains', 'verify', 'example.com', '--json')[:stdout])

          expect(payload).to include('ssl_ready' => ready, 'ssl_issuance_failed' => false)
          expect(payload['certificate_issuance_failure']).to include('renewal' => true)
        end
      end

      it 'runs the probe with --probe-tls' do
        expect(Onetime::Operations::AdminVerifyDomain).to receive(:new)
          .with(hash_including(skip_tls_probe_on_failure: false))
          .and_return(double('AdminVerify', call: verify_result(ssl_ready: nil)))

        output = run_cli_command_quietly('domains', 'verify', 'example.com', '--probe-tls')

        expect(output[:stdout]).to include('SSL Ready:        no (issuance failed)')
        expect(output[:stdout]).not_to include('TLS Probe:')
      end

      # The human output and JSON give one verdict for an inconclusive probe.
      it 'reports the same verdict in JSON with --probe-tls' do
        allow(Onetime::Operations::AdminVerifyDomain).to receive(:new)
          .and_return(double('AdminVerify', call: verify_result(ssl_ready: nil)))

        payload = JSON.parse(run_cli_command_quietly('domains', 'verify', 'example.com', '--probe-tls', '--json')[:stdout])

        expect(payload).to include('ssl_ready' => nil, 'ssl_issuance_failed' => true)
      end

      context 'in bulk mode' do
        def bulk_of(result)
          Onetime::Operations::VerifyDomain::BulkResult.new(
            total: 1, verified_count: 1, failed_count: 0, skipped_count: 0,
            results: [result], duration_seconds: 0.1
          )
        end

        before do
          allow(Onetime::CustomDomain).to receive(:load_multi).and_return([domain])
        end

        it 'gives the reason for a skipped probe' do
          result = verify_result(ssl_ready: false)
          allow(result).to receive(:tls_probe_skipped).and_return(true)
          allow(Onetime::Operations::VerifyDomain).to receive(:new).and_return(double('Verify', call: bulk_of(result)))

          output = run_cli_command_quietly('domains', 'verify', '--all')

          expect(output[:stdout]).to include(
            '  SSL: issuance failed: caa, 2 attempts',
            '  TLS probe skipped (would start a new ACME order); --probe-tls runs it',
          )
        end

        it 'counts an inconclusive probe with a current failure as ssl_failed in JSON' do
          allow(Onetime::Operations::VerifyDomain).to receive(:new)
            .and_return(double('Verify', call: bulk_of(verify_result(ssl_ready: nil))))

          payload = JSON.parse(run_cli_command_quietly('domains', 'verify', '--all', '--probe-tls', '--json')[:stdout])

          expect(payload['issue_details']['ssl_failed']).to eq(['example.com'])
          expect(payload['results'].first).to include('ssl_issuance_failed' => true)
        end

        it 'says when the failure record could not be read, even with the probe run' do
          allow(domain).to receive(:certificate_issuance_failure!).and_raise(Redis::CannotConnectError)
          allow(OT).to receive(:le)
          allow(Onetime::Operations::VerifyDomain).to receive(:new)
            .and_return(double('Verify', call: bulk_of(verify_result(ssl_ready: nil))))

          output = run_cli_command_quietly('domains', 'verify', '--all', '--probe-tls')

          expect(output[:stdout]).to include('  SSL: unavailable (could not read the issuance record)')
        end

        it 'does not read failures for a domain whose certificate verified' do
          expect(domain).not_to receive(:certificate_issuance_failure!)
          allow(Onetime::Operations::VerifyDomain).to receive(:new)
            .and_return(double('Verify', call: bulk_of(verify_result(ssl_ready: true))))

          payload = JSON.parse(run_cli_command_quietly('domains', 'verify', '--all', '--json')[:stdout])

          expect(payload['issue_details']['ssl_failed']).to eq([])
          expect(payload['results'].first).to include('ssl_issuance_failed' => false)
        end

        # A domain with no organization is not checked, so an old failure
        # record is no verdict on this run.
        it 'does not count a skipped domain as ssl_failed in JSON' do
          expect(domain).not_to receive(:certificate_issuance_failure!)
          allow(Onetime::Operations::VerifyDomain).to receive(:new)
            .and_return(double('Verify', call: bulk_of(skipped_result)))

          payload = JSON.parse(run_cli_command_quietly('domains', 'verify', '--all', '--json')[:stdout])

          expect(payload['issue_details']['ssl_failed']).to eq([])
          expect(payload['results'].first).to include(
            'skipped' => true,
            'ssl_issuance_failed' => false,
            'certificate_issuance_failure' => nil,
          )
        end

        it 'prints no SSL line for a skipped domain' do
          allow(Onetime::Operations::VerifyDomain).to receive(:new)
            .and_return(double('Verify', call: bulk_of(skipped_result)))

          output = run_cli_command_quietly('domains', 'verify', '--all')

          expect(output[:stdout]).to match(/example\.com\s+skipped/)
          expect(output[:stdout]).not_to include('  SSL:')
        end
      end

      # Single mode still shows the recorded failure as detail, without the
      # "issuance failed" verdict for a check that did not run.
      it 'reports no SSL verdict for a skipped domain', :aggregate_failures do
        allow(Onetime::Operations::AdminVerifyDomain).to receive(:new)
          .and_return(double('AdminVerify', call: skipped_result))

        output  = run_cli_command_quietly('domains', 'verify', 'example.com')
        payload = JSON.parse(run_cli_command_quietly('domains', 'verify', 'example.com', '--json')[:stdout])

        expect(output[:stdout]).to include(
          'SSL Ready:        unknown',
          'SSL Detail:       issuance failed: caa, 2 attempts',
          "3. SSL Certificate:\n   Status: UNKNOWN (issuance failed: caa",
        )
        expect(payload).to include('skipped' => true, 'ssl_issuance_failed' => false)
        expect(payload['certificate_issuance_failure']).to include('reason' => 'caa')
      end

      it 'reports no SSL verdict in JSON when verify errored' do
        result = verify_result(ssl_ready: nil)
        allow(result).to receive_messages(success?: false, error: 'lookup failed')
        allow(Onetime::Operations::AdminVerifyDomain).to receive(:new)
          .and_return(double('AdminVerify', call: result))

        payload = JSON.parse(run_cli_command_quietly('domains', 'verify', 'example.com', '--json')[:stdout])

        expect(payload).to include('ssl_issuance_failed' => false)
      end

      it 'includes the failure in JSON' do
        allow(Onetime::Operations::AdminVerifyDomain).to receive(:new)
          .and_return(double('AdminVerify', call: verify_result(ssl_ready: false)))

        payload = JSON.parse(run_cli_command_quietly('domains', 'verify', 'example.com', '--json')[:stdout])

        expect(payload['certificate_issuance_failure']).to include('reason' => 'caa', 'failures' => 2)
      end
    end

    it 'asks the op to leave the TLS probe out in bulk mode too' do
      allow(Onetime::CustomDomain).to receive(:load_multi).and_return([domain])
      empty = Onetime::Operations::VerifyDomain::BulkResult.new(
        total: 0, verified_count: 0, failed_count: 0, skipped_count: 0, results: [], duration_seconds: 0.0
      )
      expect(Onetime::Operations::VerifyDomain).to receive(:new)
        .with(hash_including(skip_tls_probe_on_failure: true)).and_return(double('Verify', call: empty))

      run_cli_command_quietly('domains', 'verify', '--all')
      expect(last_exit_code).to eq(0)
    end

    it '--dry-run runs the admin op with persist:false' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      allow(domain).to receive(:primary_organization).and_return(organization)
      allow(Onetime::CustomDomain::HomepageConfig).to receive(:find_by_domain_id).and_return(nil)
      op = double('AdminVerify', call: verify_result)
      expect(Onetime::Operations::AdminVerifyDomain).to receive(:new)
        .with(hash_including(persist: false)).and_return(op)

      output = run_cli_command_quietly('domains', 'verify', 'example.com', '--dry-run')
      expect(last_exit_code).to eq(0)
      # The org renders by public id, objid alongside for Redis debugging.
      expect(output[:stdout]).to include('Org:              on123abc (org123)')
    end

    it 'emits JSON for a single domain' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      op = double('AdminVerify', call: verify_result)
      allow(Onetime::Operations::AdminVerifyDomain).to receive(:new).and_return(op)

      output  = run_cli_command_quietly('domains', 'verify', 'example.com', '--json')
      payload = JSON.parse(output[:stdout])
      expect(payload['dry_run']).to be(false)
      expect(last_exit_code).to eq(0)
    end

    # Another change had the name lock: the virtual host was neither read nor
    # stored, and only the TXT result was saved. Without a line saying so,
    # "Persisted: yes" beside unknown SSL and resolving reads as a full check.
    context 'when the virtual host check was skipped under a busy name lock' do
      def lock_busy_result
        result = verify_result(ssl_ready: nil, is_resolving: nil)
        allow(result).to receive(:vhost_check_skipped).and_return(true)
        result
      end

      it 'says so in single mode' do
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
        allow(Onetime::Operations::AdminVerifyDomain).to receive(:new)
          .and_return(double('AdminVerify', call: lock_busy_result))

        output = run_cli_command_quietly('domains', 'verify', 'example.com')

        expect(output[:stdout]).to include(
          "Virtual Host:     not checked (another change had the name lock)\n",
          "Persisted:        yes (TXT result only)\n",
        )
      end

      it 'says so under the row in bulk mode' do
        allow(Onetime::CustomDomain).to receive(:load_multi).and_return([domain])
        bulk = Onetime::Operations::VerifyDomain::BulkResult.new(
          total: 1, verified_count: 1, failed_count: 0, skipped_count: 0,
          results: [lock_busy_result], duration_seconds: 0.1
        )
        allow(Onetime::Operations::VerifyDomain).to receive(:new).and_return(double('Verify', call: bulk))

        output = run_cli_command_quietly('domains', 'verify', '--all')

        expect(output[:stdout]).to include("  Virtual host not checked (another change had the name lock)\n")
      end

      it 'prints neither line for a full check' do
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
        allow(Onetime::Operations::AdminVerifyDomain).to receive(:new)
          .and_return(double('AdminVerify', call: verify_result))

        output = run_cli_command_quietly('domains', 'verify', 'example.com')

        expect(output[:stdout]).not_to include('Virtual Host:')
        expect(output[:stdout]).to include("Persisted:        yes\n")
      end
    end

    # A check that raised carries the error in its result. The outputs show
    # it; a script reads the exit status.
    context 'when the check itself errored' do
      def errored_result
        result = verify_result(ssl_ready: nil, is_resolving: nil)
        allow(result).to receive_messages(success?: false, error: 'lookup failed')
        result
      end

      before do
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
        allow(Onetime::Operations::AdminVerifyDomain).to receive(:new)
          .and_return(double('AdminVerify', call: errored_result))
      end

      it 'prints the error and exits 1' do
        output = run_cli_command_quietly('domains', 'verify', 'example.com')

        expect(output[:stdout]).to include('ERROR: lookup failed')
        expect(last_exit_code).to eq(1)
      end

      it 'prints the JSON result and exits 1 under --json' do
        output = run_cli_command_quietly('domains', 'verify', 'example.com', '--json')

        expect(JSON.parse(output[:stdout])).to include('dry_run' => false)
        expect(last_exit_code).to eq(1)
      end

      # A bulk run checks every domain and prints all of them. Its exit
      # status says whether a check raised for at least one.
      context 'in bulk mode' do
        def bulk_with(*results)
          Onetime::Operations::VerifyDomain::BulkResult.new(
            total: results.size, verified_count: results.count(&:dns_validated),
            failed_count: results.count { |r| !r.success? }, skipped_count: 0,
            results: results, duration_seconds: 0.1
          )
        end

        def run_bulk(*results, args: [])
          allow(Onetime::CustomDomain).to receive(:load_multi).and_return([domain])
          allow(Onetime::Operations::VerifyDomain).to receive(:new)
            .and_return(double('Verify', call: bulk_with(*results)))

          run_cli_command_quietly('domains', 'verify', '--all', *args)
        end

        it 'prints every result and exits 1', :aggregate_failures do
          output = run_bulk(verify_result, errored_result)

          expect(output[:stdout]).to include('Failed:           1')
          expect(output[:stdout]).to include('  Error: lookup failed')
          expect(output[:stdout].scan('example.com').size).to eq(2)
          expect(last_exit_code).to eq(1)
        end

        it 'prints the JSON result and exits 1 under --json', :aggregate_failures do
          output  = run_bulk(verify_result, errored_result, args: ['--json'])
          payload = JSON.parse(output[:stdout])

          expect(payload).to include('total' => 2, 'failed_count' => 1, 'dry_run' => false)
          expect(payload['results'].size).to eq(2)
          expect(last_exit_code).to eq(1)
        end

        it 'exits 0 when a domain is unverified and no check raised' do
          unverified = verify_result
          allow(unverified).to receive_messages(dns_validated: false, dns_outcome: :failed, current_state: :pending)

          run_bulk(unverified)

          expect(last_exit_code).to eq(0)
        end
      end
    end

    context 'when no domain matches the bulk filters' do
      before do
        allow(Onetime::CustomDomain).to receive(:load_multi).and_return([])
      end

      it 'says so in plain text' do
        expect(Onetime::Operations::VerifyDomain).not_to receive(:new)

        output = run_cli_command_quietly('domains', 'verify', '--all')

        expect(output[:stdout]).to include('No domains match the specified filters')
        expect(last_exit_code).to eq(0)
      end

      it 'emits an empty JSON result under --json', :aggregate_failures do
        expect(Onetime::Operations::VerifyDomain).not_to receive(:new)

        output  = run_cli_command_quietly('domains', 'verify', '--all', '--json', '--dry-run')
        payload = JSON.parse(output[:stdout])

        expect(payload).to include('total' => 0, 'results' => [], 'failed_count' => 0, 'dry_run' => true)
        expect(payload['issues']).to include('ssl_failed' => 0, 'dns_failed' => 0)
        expect(payload['issue_details']).to include('ssl_failed' => [])
        expect(last_exit_code).to eq(0)
      end
    end

    it 'exits 1 when the domain cannot be resolved' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).with('notfound.com').and_return(nil)
      allow(Onetime::CustomDomain).to receive(:find_by_extid).with('notfound.com').and_return(nil)
      allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('notfound.com').and_return(nil)

      output = run_cli_command_quietly('domains', 'verify', 'notfound.com')
      expect(output[:stdout]).to include('Domain not found: notfound.com')
      expect(last_exit_code).to eq(1)
    end

    it 'rejects a non-positive --limit in bulk mode instead of crashing on take(-1)' do
      output = run_cli_command_quietly('domains', 'verify', '--all', '--limit', '-1')
      expect(output[:stdout]).to include('--limit must be a positive integer')
      expect(last_exit_code).to eq(1)
    end

    it 'reports a rejected --limit as JSON under --json' do
      output = run_cli_command_quietly('domains', 'verify', '--all', '--limit', '0', '--json')
      expect(JSON.parse(output[:stdout])['error']).to include('--limit')
      expect(last_exit_code).to eq(1)
    end

    it 'rejects --limit in single mode instead of silently ignoring it' do
      expect(Onetime::Operations::AdminVerifyDomain).not_to receive(:new)

      output = run_cli_command_quietly('domains', 'verify', 'example.com', '--limit', '-1')
      expect(output[:stdout]).to include('Bulk-mode options require --all: --limit')
      expect(last_exit_code).to eq(1)
    end

    it 'rejects the bulk filters in single mode, naming each one' do
      output = run_cli_command_quietly(
        'domains', 'verify', 'example.com', '--orphaned', '--org-id', 'org123', '--rate-limit', '2.0'
      )
      expect(output[:stdout]).to include('--rate-limit')
      expect(output[:stdout]).to include('--orphaned')
      expect(output[:stdout]).to include('--org-id')
      expect(last_exit_code).to eq(1)
    end

    it 'reports rejected bulk-mode options as JSON under --json' do
      output = run_cli_command_quietly('domains', 'verify', 'example.com', '--unverified', '--json')
      expect(JSON.parse(output[:stdout])['error']).to include('--unverified')
      expect(last_exit_code).to eq(1)
    end

    context 'when a check is indeterminate past the confirmation window' do
      def expired_result
        double('VerifyResult',
          domain: domain, success?: true, dns_validated: false, dns_indeterminate: true,
          dns_outcome: :confirmation_expired, confirmation_expired: true,
          dns_message: 'DNS lookup failed (indeterminate)', ssl_ready: true,
          is_resolving: true, previous_state: :verified, current_state: :resolving,
          changed?: true, persisted: true, error: nil, skipped: false, tls_probe_skipped: false,
          vhost_check_skipped: false,
          to_h: { current_state: :resolving, dns_outcome: :confirmation_expired })
      end

      def bulk_result
        Onetime::Operations::VerifyDomain::BulkResult.new(
          total: 1, verified_count: 0, failed_count: 0, skipped_count: 0,
          indeterminate_count: 1, demoted_count: 1, confirmation_expired_count: 1,
          results: [expired_result], duration_seconds: 0.1
        )
      end

      before do
        allow(Onetime::CustomDomain).to receive(:load_multi).and_return([domain])
      end

      it 'names the outcome in single mode' do
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
        allow(Onetime::Operations::AdminVerifyDomain).to receive(:new)
          .and_return(double('AdminVerify', call: expired_result))

        output = run_cli_command_quietly('domains', 'verify', 'example.com')
        expect(output[:stdout]).to include('DNS Validated:    expired')
        expect(output[:stdout]).to include('Status: CONFIRMATION_EXPIRED')
      end

      it 'counts and labels it in the bulk summary' do
        allow(Onetime::Operations::VerifyDomain).to receive(:new)
          .and_return(double('Verify', call: bulk_result))

        output = run_cli_command_quietly('domains', 'verify', '--all')
        expect(output[:stdout]).to match(/Expired:\s+1/)
        expect(output[:stdout]).to match(/example\.com\s+expired/)
      end

      it 'lists it under issues in bulk JSON' do
        allow(Onetime::Operations::VerifyDomain).to receive(:new)
          .and_return(double('Verify', call: bulk_result))

        payload = JSON.parse(run_cli_command_quietly('domains', 'verify', '--all', '--json')[:stdout])
        expect(payload['confirmation_expired_count']).to eq(1)
        expect(payload['issue_details']['dns_expired']).to eq(['example.com'])
      end
    end

    context 'with bulk pacing' do
      let(:empty_bulk) do
        Onetime::Operations::VerifyDomain::BulkResult.new(
          total: 0, verified_count: 0, failed_count: 0, skipped_count: 0, results: [], duration_seconds: 0.0
        )
      end

      before do
        allow(Onetime::CustomDomain).to receive(:load_multi).and_return([domain])
      end

      it 'leaves pacing to the validation strategy when --rate-limit is omitted' do
        expect(Onetime::Operations::VerifyDomain).to receive(:new)
          .with(hash_including(rate_limit: nil)).and_return(double('Verify', call: empty_bulk))

        run_cli_command_quietly('domains', 'verify', '--all')
        expect(last_exit_code).to eq(0)
      end

      it 'passes an explicit --rate-limit through as a number, including 0' do
        expect(Onetime::Operations::VerifyDomain).to receive(:new)
          .with(hash_including(rate_limit: 0.0)).and_return(double('Verify', call: empty_bulk))

        run_cli_command_quietly('domains', 'verify', '--all', '--rate-limit', '0')
        expect(last_exit_code).to eq(0)
      end
    end

    it 'still verifies a single domain when only mode-agnostic flags are given' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      allow(domain).to receive_messages(primary_organization: organization, identifier: 'example.com')
      allow(Onetime::CustomDomain::HomepageConfig).to receive(:find_by_domain_id).and_return(nil)
      op = double('AdminVerify', call: verify_result)
      allow(Onetime::Operations::AdminVerifyDomain).to receive(:new).and_return(op)

      run_cli_command_quietly('domains', 'verify', 'example.com', '--dry-run', '--json')
      expect(last_exit_code).to eq(0)
    end
  end

  describe 'list subcommand' do
    let(:rows) do
      [
        { domain_id: 'example.com', display_domain: 'example.com', org_id: 'org123',
          org_name: 'Test Org', verified: true, verification_state: 'verified', created: 1, updated: 2 },
        { domain_id: 'orphan.com', display_domain: 'orphan.com', org_id: '',
          org_name: 'Unknown', verified: false, verification_state: 'pending', created: 1, updated: 2 },
      ]
    end

    def stub_list(returned_rows)
      op = double('List', call: double('ListResult', domains: returned_rows))
      allow(Onetime::Operations::Domains::List).to receive(:new).and_return(op)
      op
    end

    it 'lists all domains via the shared op' do
      stub_list(rows)

      output = run_cli_command_quietly('domains', 'list')
      expect(output[:stdout]).to include('2 custom domains')
      expect(output[:stdout]).to include('example.com')
      expect(last_exit_code).to eq(0)
    end

    it 'drives the op in unpaginated (per_page: nil) CLI mode' do
      op = double('List', call: double('ListResult', domains: rows))
      expect(Onetime::Operations::Domains::List).to receive(:new)
        .with(hash_including(per_page: nil)).and_return(op)

      run_cli_command_quietly('domains', 'list')
      expect(last_exit_code).to eq(0)
    end

    it 'filters orphaned domains client-side' do
      stub_list(rows)

      output = run_cli_command_quietly('domains', 'list', '--orphaned')
      expect(output[:stdout]).to include('1 custom domains')
      expect(output[:stdout]).to include('orphan.com')
    end

    it 'emits JSON' do
      stub_list(rows)

      output  = run_cli_command_quietly('domains', 'list', '--json')
      payload = JSON.parse(output[:stdout])
      expect(payload['count']).to eq(2)
      expect(last_exit_code).to eq(0)
    end

    it 'rejects a non-positive --limit instead of crashing on first(-1)' do
      stub_list(rows)

      output = run_cli_command_quietly('domains', 'list', '--limit', '-1')
      expect(output[:stdout]).to include('--limit must be a positive integer')
      expect(last_exit_code).to eq(1)
    end

    describe 'org filters accept either identifier form' do
      let(:list_org) { double('Organization', objid: 'org123', extid: 'on123abc') }

      before do
        stub_list(rows)
        allow(Onetime::Organization).to receive_messages(find_by_extid: nil, load: nil)
      end

      it 'filters --org-extid given an objid' do
        allow(Onetime::Organization).to receive(:load).with('org123').and_return(list_org)

        output = run_cli_command_quietly('domains', 'list', '--org-extid', 'org123')
        expect(output[:stdout]).to include('1 custom domains')
        expect(output[:stdout]).to include('example.com')
      end

      it 'filters --org-id given an extid' do
        allow(Onetime::Organization).to receive(:find_by_extid).with('on123abc').and_return(list_org)

        output = run_cli_command_quietly('domains', 'list', '--org-id', 'on123abc')
        expect(output[:stdout]).to include('1 custom domains')
      end

      it 'keeps an unresolvable --org-id as a raw objid filter' do
        output = run_cli_command_quietly('domains', 'list', '--org-id', 'org123')
        expect(output[:stdout]).to include('1 custom domains')
      end

      it 'exits 1 when --org-extid resolves to nothing' do
        output = run_cli_command_quietly('domains', 'list', '--org-extid', 'on_missing')
        expect(output[:stdout]).to include('Organization not found: on_missing')
        expect(last_exit_code).to eq(1)
      end
    end

    it 'groups duplicate display_domain records (the shadow-record diagnostic)' do
      dupes = [
        { domain_id: 'a1', display_domain: 'dup.com', org_id: 'org123', org_name: 'Test Org',
          verified: true, verification_state: 'verified', created: 1, updated: 2 },
        { domain_id: 'a2', display_domain: 'dup.com', org_id: '', org_name: 'Unknown',
          verified: false, verification_state: 'pending', created: 1, updated: 2 },
      ]
      stub_list(dupes)

      output = run_cli_command_quietly('domains', 'list')
      expect(output[:stdout]).to include('dup.com (2 records)')
      expect(output[:stdout]).to include('DUPLICATES')
    end
  end

  describe 'probe subcommand' do
    let(:healthy_result) do
      {
        timestamp: '2026-07-25T00:00:00Z',
        domain: 'example.com',
        url: 'https://example.com',
        http: { status_code: 200, status_message: 'OK', success: true },
        ssl: {
          valid: true, subject: '/CN=example.com', issuer: '/CN=Test CA',
          not_before: '2026-01-01T00:00:00Z', not_after: '2027-01-01T00:00:00Z',
          days_until_expiry: 180, expired: false, not_yet_valid: false
        },
        health: 'healthy'
      }
    end

    def stub_probe(result)
      probe = double('Probe', call: result)
      allow(Onetime::Operations::Domains::Probe).to receive(:new).and_return(probe)
      probe
    end

    it 'requires a domain name' do
      output = run_cli_command_quietly('domains', 'probe')
      expect(output[:stderr]).to include('was called with no arguments')
    end

    it 'exits 1 when the domain cannot be resolved' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).with('notfound.com').and_return(nil)
      allow(Onetime::CustomDomain).to receive(:find_by_extid).with('notfound.com').and_return(nil)
      allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('notfound.com').and_return(nil)

      output = run_cli_command_quietly('domains', 'probe', 'notfound.com')
      expect(output[:stdout]).to include('Domain not found: notfound.com')
      expect(last_exit_code).to eq(1)
    end

    it 'emits a JSON error and exits 1 when the domain cannot be resolved with --json' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).with('notfound.com').and_return(nil)
      allow(Onetime::CustomDomain).to receive(:find_by_extid).with('notfound.com').and_return(nil)
      allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('notfound.com').and_return(nil)

      output = run_cli_command_quietly('domains', 'probe', 'notfound.com', '--json')
      expect(JSON.parse(output[:stdout])['error']).to include('notfound.com')
      expect(last_exit_code).to eq(1)
    end

    it 'reports a healthy domain' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      stub_probe(healthy_result)

      output = run_cli_command_quietly('domains', 'probe', 'example.com')
      expect(output[:stdout]).to include('HEALTHY')
      expect(last_exit_code).to eq(0)
    end

    it 'emits the op result hash verbatim with --json (parity contract)' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      stub_probe(healthy_result)

      output  = run_cli_command_quietly('domains', 'probe', 'example.com', '--json')
      payload = JSON.parse(output[:stdout])

      expect(payload.keys).to contain_exactly('timestamp', 'domain', 'url', 'http', 'ssl', 'health')
      expect(payload['health']).to eq('healthy')
    end

    it 'exits 0 when the domain is unhealthy (health is an answer, not a failure)' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      stub_probe(
        timestamp: '2026-07-25T00:00:00Z',
        domain: 'example.com',
        url: 'https://example.com',
        http: { error: 'DNS Resolution Failed', message: 'getaddrinfo' },
        health: 'dns_error'
      )

      output = run_cli_command_quietly('domains', 'probe', 'example.com')
      expect(output[:stdout]).to include('DNS resolution failed')
      expect(last_exit_code).to eq(0)
    end

    it 'resolves the domain by extid' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).with('cd123abc').and_return(nil)
      allow(Onetime::CustomDomain).to receive(:find_by_extid).with('cd123abc').and_return(domain)
      stub_probe(healthy_result)

      output = run_cli_command_quietly('domains', 'probe', 'cd123abc')
      expect(output[:stdout]).to include('HEALTHY')
      expect(last_exit_code).to eq(0)
    end

    # dry-cli does not coerce `type: :integer`; the command must, or a String
    # timeout reaches Net::HTTP and raises inside IO.select.
    it 'passes --timeout to the op as an Integer and does not clamp it' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      probe = double('Probe', call: healthy_result)
      expect(Onetime::Operations::Domains::Probe).to receive(:new)
        .with(hostname: 'example.com', timeout: 120, insecure: false)
        .and_return(probe)

      run_cli_command_quietly('domains', 'probe', 'example.com', '--timeout', '120')
      expect(last_exit_code).to eq(0)
    end

    it 'rejects a non-numeric --timeout' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      expect(Onetime::Operations::Domains::Probe).not_to receive(:new)

      output = run_cli_command_quietly('domains', 'probe', 'example.com', '--timeout', 'soon')
      expect(output[:stdout]).to include('--timeout must be an integer')
      expect(last_exit_code).to eq(1)
    end
  end

  describe 'repair subcommand' do
    let(:orphan) do
      double('OrphanDomain',
        domainid: 'orphan.com',
        display_domain: 'orphan.com',
        org_id: '',
        extid: 'cdorphan',
        updated: Time.now.to_i,
        save: true,
        'updated=': nil,
        'org_id=': nil
      )
    end

    it 'requires a domain name' do
      output = run_cli_command_quietly('domains', 'repair')
      expect(output[:stderr]).to include('was called with no arguments')
    end

    it 'detects and repairs domain issues with --yes' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      allow(Onetime::Organization).to receive(:load).and_return(organization)
      allow(organization).to receive(:list_domains).and_return([])  # Domain not in collection
      allow(organization).to receive(:add_domain)
      allow(domain).to receive(:save)

      output = run_cli_command_quietly('domains', 'repair', 'example.com', '--yes')
      expect(output[:stdout]).to include('Repair complete')
      expect(last_exit_code).to eq(0)
    end

    it 'exits 1 when the domain cannot be resolved' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).with('notfound.com').and_return(nil)
      allow(Onetime::CustomDomain).to receive(:find_by_extid).with('notfound.com').and_return(nil)
      allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('notfound.com').and_return(nil)

      output = run_cli_command_quietly('domains', 'repair', 'notfound.com', '--yes')
      expect(output[:stdout]).to include('Domain not found: notfound.com')
      expect(last_exit_code).to eq(1)
    end

    it 'exits 1 when an orphaned domain is repaired without --org-id' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(orphan)

      output = run_cli_command_quietly('domains', 'repair', 'orphan.com', '--yes')
      expect(output[:stdout]).to include('orphaned')
      expect(last_exit_code).to eq(1)
    end

    context 'when adopting an orphan with --org-id' do
      let(:report) do
        Onetime::Operations::Domains::AdoptionReport.new(
          extid: 'cdorphan', txt_record: '_onetime-challenge-abc1234.orphan.com', txt_value: 'd' * 32,
          configs: %w[homepage api], brand_keys: 1, logo: false, icon: false, receipts: 0,
        )
      end

      # The adoption itself (CustomDomain.claim_orphaned_domain) and the
      # report are covered against the datastore in domain_toolbox_try.rb.
      before do
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(orphan)
        allow(Onetime::Organization).to receive(:find_by_extid).with('on123abc').and_return(organization)
        allow(Onetime::Organization).to receive(:load).and_return(nil)
        allow(Onetime::CustomDomain).to receive(:claim_orphaned_domain).and_return(orphan)
        allow(Onetime::Operations::Domains::AdoptionReport).to receive(:for).with(orphan).and_return(report)
      end

      it 'resolves --org-id by extid when Organization.load misses' do
        output = run_cli_command_quietly('domains', 'repair', 'orphan.com', '--org-id', 'on123abc', '--yes')
        expect(output[:stdout]).to include('Repair complete')
        expect(output[:stdout]).to include('Assigned to organization org123')
        expect(Onetime::CustomDomain).to have_received(:claim_orphaned_domain).with(orphan, 'org123')
        expect(last_exit_code).to eq(0)
      end

      it 'reports the adoption, the reset and the state the record kept' do
        output = run_cli_command_quietly('domains', 'repair', 'orphan.com', '--org-id', 'on123abc', '--yes')

        expect(output[:stdout]).to include(
          "Ownership verification reset; new TXT value _onetime-challenge-abc1234.orphan.com = #{'d' * 32}",
        ).and include('Kept from the earlier owner: configs: homepage, api; brand (1 field)')
      end

      it 'says in the plan that adopting resets the verification' do
        output = run_cli_command_quietly('domains', 'repair', 'orphan.com', '--org-id', 'on123abc', '--dry-run')

        expect(output[:stdout]).to include('Domain is orphaned (no org_id); adopting it resets its ownership verification and removes its SSO configuration')
        expect(Onetime::CustomDomain).not_to have_received(:claim_orphaned_domain)
      end

      it 'shows a refused adoption as an error and exits 1' do
        allow(Onetime::CustomDomain).to receive(:claim_orphaned_domain)
          .and_raise(Onetime::Problem, 'Domain is registered to another organization')

        output = run_cli_command_quietly('domains', 'repair', 'orphan.com', '--org-id', 'on123abc', '--yes')

        expect([output[:stdout], last_exit_code]).to match([include('Error: Domain is registered to another organization'), 1])
      end
    end

    it 'exits 1 before prompting when --org-id cannot be resolved' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(orphan)
      allow(Onetime::Organization).to receive(:find_by_extid).with('nope').and_return(nil)
      allow(Onetime::Organization).to receive(:load).and_return(nil)

      output = run_cli_command_quietly('domains', 'repair', 'orphan.com', '--org-id', 'nope')
      expect(output[:stdout]).to include('Organization not found: nope')
      expect(output[:stdout]).not_to include('Apply')
      expect(last_exit_code).to eq(1)
    end

    it 'refuses --org-id against a domain that already has an org and points at transfer' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      allow(Onetime::Organization).to receive(:find_by_extid).with('on999xyz').and_return(organization)

      output = run_cli_command_quietly('domains', 'repair', 'example.com', '--org-id', 'on999xyz', '--yes')
      expect(output[:stdout]).to include('domains transfer example.com --to-org <ORG> --apply')
      expect(last_exit_code).to eq(1)
    end

    it 'names the adopting command, with --apply, for an orphan given no --org-id' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(orphan)
      allow(Onetime::Organization).to receive(:load).and_return(nil)

      output = run_cli_command_quietly('domains', 'repair', 'orphan.com', '--apply')
      expect(output[:stdout]).to include('bin/ots domains repair orphan.com --org-id <ORG> --apply')
      expect(last_exit_code).to eq(1)
    end

    it '--dry-run prints the plan and mutates nothing' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      allow(Onetime::Organization).to receive(:load).and_return(organization)
      allow(organization).to receive(:list_domains).and_return([])
      allow(organization).to receive(:add_domain)

      output = run_cli_command_quietly('domains', 'repair', 'example.com', '--dry-run')
      expect(output[:stdout]).to include('DRY RUN — nothing was written')
      expect(output[:stdout]).to include('Re-run with --apply to repair.')
      expect(organization).not_to have_received(:add_domain)
      expect(last_exit_code).to eq(0)
    end

    it 'is a dry run by default, never prompting' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      allow(Onetime::Organization).to receive(:load).and_return(organization)
      allow(organization).to receive(:list_domains).and_return([])
      allow(organization).to receive(:add_domain)
      allow($stdin).to receive(:gets).and_return("y\n")

      output = run_cli_command_quietly('domains', 'repair', 'example.com')
      expect(output[:stdout]).to include('DRY RUN — nothing was written')
      expect($stdin).not_to have_received(:gets)
      expect(organization).not_to have_received(:add_domain)
      expect(last_exit_code).to eq(0)
    end

    it 'refuses --apply with --dry-run' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      allow(Onetime::Organization).to receive(:load).and_return(organization)
      allow(organization).to receive(:list_domains).and_return([])
      allow(organization).to receive(:add_domain)

      output = run_cli_command_quietly('domains', 'repair', 'example.com', '--dry-run', '--yes')
      expect(output[:stdout]).to include('contradictory')
      expect(organization).not_to have_received(:add_domain)
      expect(last_exit_code).to eq(1)
    end

    it '--json --yes emits the Result shape' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      allow(Onetime::Organization).to receive(:load).and_return(organization)
      allow(organization).to receive(:list_domains).and_return([])
      allow(organization).to receive(:add_domain)
      allow(domain).to receive(:save)

      output  = run_cli_command_quietly('domains', 'repair', 'example.com', '--yes', '--json')
      payload = JSON.parse(output[:stdout])

      expect(payload.keys).to contain_exactly(
        'status', 'domain_id', 'extid', 'display_domain', 'issues', 'repairs_applied', 'dry_run'
      )
      expect(payload['status']).to eq('repaired')
      expect(payload['dry_run']).to be(false)
      expect(last_exit_code).to eq(0)
    end

    it 'a bare --json emits the plan and exits 0' do
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(domain)
      allow(Onetime::Organization).to receive(:load).and_return(organization)
      allow(organization).to receive(:list_domains).and_return([])
      allow(organization).to receive(:add_domain)

      output = run_cli_command_quietly('domains', 'repair', 'example.com', '--json')
      expect(JSON.parse(output[:stdout])).to include('status' => 'planned', 'dry_run' => true)
      expect(organization).not_to have_received(:add_domain)
      expect(last_exit_code).to eq(0)
    end
  end

  # `bulk-repair` is retired. Its deprecation-shim coverage lives with its
  # replacement, in spec/cli/domains_doctor_command_spec.rb.

  describe 'orphaned subcommand' do
    it 'lists domains without organization' do
      orphaned_domain = double('Domain',
        domainid: 'orphaned.com',
        domain_name: 'orphaned.com',
        display_domain: 'orphaned.com',
        org_id: '',
        verified: 'true',
        verification_state: 'verified',
        created: Time.now.to_i
      )
      allow(Onetime::CustomDomain).to receive_message_chain(:instances, :all).and_return([orphaned_domain.domainid])
      allow(Onetime::CustomDomain).to receive(:find_by_identifier).and_return(orphaned_domain)

      output = run_cli_command_quietly('domains', 'orphaned')
      expect(output[:stdout]).to include('orphaned custom domains')
    end
  end
end
