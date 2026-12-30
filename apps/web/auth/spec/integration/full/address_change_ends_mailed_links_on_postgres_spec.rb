# apps/web/auth/spec/integration/full/address_change_ends_mailed_links_on_postgres_spec.rb
#
# frozen_string_literal: true

# The examples of address_change_ends_mailed_links_spec.rb on PostgreSQL, and
# the one that SQLite cannot show: a change that is not committed yet when the
# email is about to go out.
#
# Run: tests/lanes/run full-pg-agnostic --only apps/web/auth/spec/integration/full/address_change_ends_mailed_links_on_postgres_spec.rb

require_relative '../../spec_helper'
require_relative '../../support/shared_examples/address_change_ends_mailed_links_examples'

RSpec.describe 'An address change ends the links mailed before it, on PostgreSQL',
  :postgres_database, type: :integration do
  before(:all) { boot_onetime_app }

  include_examples 'an address change ends the mailed links'

  # A link that is being used locks its key first and the account second.
  it 'changes the address also when a link is used at the same moment', :aggregate_failures do
    add_mailed_keys
    key_locked = Queue.new
    using      = Thread.new do
      db.transaction do
        db[:account_password_reset_keys].where(id: account_id).for_update.first
        key_locked << true
        sleep 0.4
        db[:accounts].where(id: account_id).for_update.first
      end
    end
    key_locked.pop

    expect(change_email.status).to eq(:success)

    using.join
    expect(db[:accounts].where(id: account_id).get(:email)).to eq(new_address)
    expect_old_links_to_be_dead
  end

  it 'waits for a change that is not committed yet, and then mails nothing', :aggregate_failures do
    keys_gone = Queue.new
    commit    = Queue.new
    retire    = Auth::Operations::RetireMailedKeys.method(:call)
    allow(Auth::Operations::RetireMailedKeys).to receive(:call) do |**args|
      retire.call(**args)
      keys_gone << true
      commit.pop
    end

    # The request has read the account. The change then runs up to its commit,
    # so it has looked for keys before the request writes one.
    changing = nil
    during_reset_request do
      changing = Thread.new { change_email }
      keys_gone.pop
    end
    committer = Thread.new do
      sleep 0.5
      commit << true
    end

    request_reset

    expect(changing.value.status).to eq(:success)
    committer.join
    expect(mails).to be_empty
  end
end
