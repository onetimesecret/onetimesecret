# frozen_string_literal: true

require 'spec_helper'
require 'onetime/cli'

RSpec.describe Onetime::CLI::RotatePendingInvitationsCommand do
  let(:inviter) { double('Inviter', email: 'admin@example.com', locale: 'en') }
  let(:invitation) do
    double('Invitation', objid: 'inv-123', pending?: true, expired?: false,
      invited_email: 'recipient@example.com', role: 'member',
      inviter: inviter, invited_at: 0)
  end
  let(:staged_ids) { ['inv-123'] }
  let(:organization) do
    double('Organization', extid: 'on-test', display_name: 'Example',
      contact_email: nil, list_pending_invitations: [invitation],
      pending_invitations: double('StagingSet', to_a: staged_ids))
  end

  before do
    allow(subject).to receive(:boot_application!)
    allow(Onetime::Organization).to receive(:instances).and_return(['org-123'])
    allow(Onetime::Organization).to receive(:load).with('org-123').and_return(organization)
    allow(Onetime::OrganizationMembership).to receive(:load).with('inv-123').and_return(invitation)
    allow(invitation).to receive(:token).and_return('old-token', 'new-token')
    allow(invitation).to receive(:generate_token!)
    allow(invitation).to receive(:invited_at=)
    allow(invitation).to receive(:save)
    allow(invitation).to receive(:update_in_class_token_lookup)
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
  end

  it 'previews without changing a token or mailing a new link' do
    expect { subject.call }.to output(/Dry run/).to_stdout
    expect(invitation).not_to have_received(:generate_token!)
    expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
  end

  it 'invalidates the old token and mails a fresh link' do
    expect { subject.call(run: true) }.to output(/Rotated and queued\/delivered: 1/).to_stdout

    expect(invitation).to have_received(:update_in_class_token_lookup).with('old-token')
    expect(Onetime::Jobs::Publisher).to have_received(:enqueue_email).with(
      :organization_invitation,
      hash_including(invite_token: 'new-token', invited_email: 'recipient@example.com'),
      fallback: :sync_raise,
    )
  end

  it 'excludes expired invitations from both the preview and rotation' do
    allow(invitation).to receive(:expired?).and_return(true)

    expect { subject.call }.to output(/Pending invitations: 0/).to_stdout
    expect { subject.call(run: true) }.to output(/Rotated and queued\/delivered: 0/).to_stdout
    expect(invitation).not_to have_received(:generate_token!)
    expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
  end

  it 'reports a synchronous delivery failure after rotating the token' do
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email)
      .and_raise(Onetime::Mail::DeliveryError.new('SMTP unreachable', transient: true))
    allow(subject).to receive(:puts)
    allow(subject).to receive(:warn)

    expect { subject.call(run: true) }
      .to raise_error(Onetime::Problem, 'Invitation rotation incomplete')
    expect(subject).to have_received(:puts).with('Rotated and queued/delivered: 0. Failed: 1.')
    expect(subject).to have_received(:warn).with(/Invitation inv-123.*SMTP unreachable/)
    expect(subject).to have_received(:warn).with(/old links may already be invalid/)
  end

  # A rerun of everything would replace the links that were just delivered
  # and mail each of those invitees a second time.
  it 'names the failed invitations and the command that reruns only those' do
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(false)
    allow(subject).to receive(:puts)
    allow(subject).to receive(:warn)

    expect { subject.call(run: true) }.to raise_error(Onetime::Problem, 'Invitation rotation incomplete')
    expect(subject).to have_received(:warn).with('Failed: inv-123')
    expect(subject).to have_received(:warn)
      .with(/migrations rotate-pending-invitations --run --only inv-123$/)
  end

  it 'reports an --only id that is not a pending invitation and rotates nothing for it' do
    allow(subject).to receive(:puts)

    subject.call(run: true, only: ['inv-999'])

    expect(subject).to have_received(:puts).with('Pending invitations: 0')
    expect(subject).to have_received(:puts).with('Not a pending invitation, left alone: inv-999')
    expect(invitation).not_to have_received(:generate_token!)
    expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
  end

  # Through the CLI's own registry and option parser, which is where an empty
  # list and an omitted option could come to look the same.
  describe '--only on the command line' do
    before do
      allow_any_instance_of(described_class).to receive(:boot_application!) { @booted = true }
    end

    def run_cli(*args)
      Dry::CLI.new(Onetime::CLI).call(
        arguments: ['migrations', 'rotate-pending-invitations', *args],
      )
    end

    {
      'an empty string' => ['--only', ''],
      'an empty value after =' => ['--only='],
      'a lone separator' => ['--only', ','],
      'several separators' => ['--only', ',,'],
      'separators and spaces' => ['--only', ' , '],
      'a repeated empty value' => ['--only', '', '--only', ' , '],
    }.each do |label, args|
      it "refuses #{label} before boot and rotates nothing" do
        expect { run_cli('--run', *args) }.to raise_error(Onetime::Problem, /--only was given without an invitation id/)

        expect(@booted).to be_nil
        expect(invitation).not_to have_received(:generate_token!)
        expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
      end
    end

    it 'refuses an empty selection in a dry run too' do
      expect { run_cli('--only', '') }.to raise_error(Onetime::Problem, /--only was given without/)
      expect(@booted).to be_nil
    end

    # The parser hands the command every token it does not know. An id typed
    # without --only would leave the whole batch selected, and an id after a
    # space in the list would be left out, neither with a word of warning.
    {
      'an id given without --only' => ['inv-999'],
      'an id after a space in the list' => ['--only', 'inv-999,', 'inv-123'],
      'an --only after the -- that ends the options' => ['--', '--only', 'inv-999'],
    }.each do |label, args|
      it "refuses #{label} before boot and rotates nothing" do
        expect { run_cli('--run', *args) }.to raise_error(Onetime::Problem, /\AUnexpected argument/)

        expect(@booted).to be_nil
        expect(invitation).not_to have_received(:generate_token!)
        expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
      end
    end

    it 'refuses an unexpected argument in a dry run too, and names it' do
      expect { run_cli('inv-999', 'inv-998') }
        .to raise_error(Onetime::Problem, /\AUnexpected arguments: inv-999 inv-998\. Nothing was changed\./)
      expect(@booted).to be_nil
    end

    it 'selects every pending invitation when the option is left out' do
      expect { run_cli('--run') }.to output(/Pending invitations: 1\n.*delivered: 1\. Failed: 0/m).to_stdout
      expect(@booted).to be(true)
    end

    # Every id named is in the run, whichever --only named it.
    {
      'a repeated --only' => ['--only', 'inv-123', '--only', 'inv-998', '--only', 'inv-999'],
      'repeated lists' => ['--only', 'inv-123,inv-998', '--only=inv-999'],
      'an empty value after the ids, as an empty list entry would be' =>
        ['--only', 'inv-123,inv-998', '--only', 'inv-999', '--only', ''],
    }.each do |label, args|
      it "adds up #{label}" do
        expect { run_cli('--run', *args) }
          .to output(/Pending invitations: 1\nNot a pending invitation, left alone: inv-998, inv-999\n.*delivered: 1\./m).to_stdout
      end
    end

    it 'reads the ids around spaces and empty entries' do
      expect { run_cli('--run', '--only', ' inv-123, ,inv-999') }
        .to output(/Pending invitations: 1\nNot a pending invitation, left alone: inv-999\n.*delivered: 1\./m).to_stdout
    end
  end

  it 'mails nobody when the invitation leaves the staging set while it is rotated' do
    lookup = double('TokenLookup', remove_field: true)
    allow(Onetime::OrganizationMembership).to receive(:token_lookup).and_return(lookup)
    allow(invitation).to receive(:save) { staged_ids.clear }
    allow(subject).to receive(:puts)
    allow(subject).to receive(:warn)

    expect { subject.call(run: true) }.to raise_error(Onetime::Problem, 'Invitation rotation incomplete')
    expect(lookup).to have_received(:remove_field).with('new-token')
    expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
    expect(subject).to have_received(:warn).with(/Invitation inv-123.*no link was mailed/)
  end

  it 'counts a false publisher result as a failure' do
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(false)
    allow(subject).to receive(:puts)
    allow(subject).to receive(:warn)

    expect { subject.call(run: true) }
      .to raise_error(Onetime::Problem, 'Invitation rotation incomplete')
    expect(subject).to have_received(:puts).with('Rotated and queued/delivered: 0. Failed: 1.')
    expect(subject).to have_received(:warn).with(/Invitation inv-123.*not queued or delivered/)
  end

  it 'keeps the old link usable when no sender can deliver a replacement' do
    allow(invitation).to receive(:inviter).and_return(nil)
    allow(organization).to receive(:contact_email).and_return(nil)
    allow(subject).to receive(:warn)

    expect { subject.call(run: true) }.to raise_error(Onetime::Problem, 'Invitation rotation incomplete')
    expect(invitation).not_to have_received(:generate_token!)
    expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
  end
end
