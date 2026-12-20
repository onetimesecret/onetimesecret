# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Onetime::Organization, '.create!' do
  it 'rejects an anonymous owner before building the organization' do
    owner = instance_double(Onetime::Customer, objid: 'anonymous', anonymous?: true)
    expect(described_class).not_to receive(:new)

    expect { described_class.create!('Example', owner, 'org@example.com') }
      .to raise_error(Onetime::Problem, /anonymous customer/)
  end
end
