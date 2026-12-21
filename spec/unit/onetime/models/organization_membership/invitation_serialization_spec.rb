# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Onetime::OrganizationMembership do
  it 'does not return the emailed invitation token in management responses' do
    invitation = described_class.new(
      organization_objid: 'org-test',
      invited_email: 'invitee@example.com',
      role: 'member',
      status: 'pending',
      token: 'email-only-token',
      invited_at: Familia.now.to_f,
    )
    allow(invitation).to receive(:organization).and_return(double(extid: 'on-test'))

    fields = invitation.safe_dump.keys.map(&:to_s)

    expect(fields).to include('id', 'organization_id', 'email')
    expect(fields).not_to include('token')
  end
end
