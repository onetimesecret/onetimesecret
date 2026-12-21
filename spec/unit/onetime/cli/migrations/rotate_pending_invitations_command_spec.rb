# frozen_string_literal: true

require 'spec_helper'
require 'onetime/cli'

RSpec.describe Onetime::CLI::RotatePendingInvitationsCommand do
  let(:inviter) { double('Inviter', email: 'admin@example.com', locale: 'en') }
  let(:invitation) do
    double('Invitation', objid: 'inv-123', pending?: true,
      invited_email: 'recipient@example.com', role: 'member',
      inviter: inviter, invited_at: 0)
  end
  let(:organization) do
    double('Organization', extid: 'on-test', display_name: 'Example',
      contact_email: nil, list_pending_invitations: [invitation])
  end

  before do
    allow(subject).to receive(:boot_application!)
    allow(Onetime::Organization).to receive(:instances).and_return(['org-123'])
    allow(Onetime::Organization).to receive(:load).with('org-123').and_return(organization)
    allow(invitation).to receive(:token).and_return('old-token', 'new-token')
    allow(invitation).to receive(:generate_token!)
    allow(invitation).to receive(:invited_at=)
    allow(invitation).to receive(:save)
    allow(invitation).to receive(:update_in_class_token_lookup)
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email)
  end

  it 'previews without changing a token or mailing a new link' do
    expect { subject.call }.to output(/Dry run/).to_stdout
    expect(invitation).not_to have_received(:generate_token!)
    expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
  end

  it 'invalidates the old token and mails a fresh link' do
    expect { subject.call(run: true) }.to output(/Rotated and mailed: 1/).to_stdout

    expect(invitation).to have_received(:update_in_class_token_lookup).with('old-token')
    expect(Onetime::Jobs::Publisher).to have_received(:enqueue_email).with(
      :organization_invitation,
      hash_including(invite_token: 'new-token', invited_email: 'recipient@example.com'),
      fallback: :sync,
    )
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
