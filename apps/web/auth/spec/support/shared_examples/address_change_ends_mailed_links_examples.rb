# apps/web/auth/spec/support/shared_examples/address_change_ends_mailed_links_examples.rb
#
# frozen_string_literal: true

require 'rack/test'

# For address_change_ends_mailed_links_spec.rb and its PostgreSQL copy.
RSpec.shared_examples 'an address change ends the mailed links' do
  include Rack::Test::Methods

  let(:db) { Auth::Database.connection }
  let(:run) { SecureRandom.hex(6) }
  let(:old_address) { "old-#{run}@change.example.com" }
  let(:new_address) { "new-#{run}@change.example.com" }
  let(:mails) { [] }
  let(:deleted_keys) { [:account_password_reset_keys, :account_email_auth_keys, :account_login_change_keys] }
  let(:replaced_keys) { [:account_verification_keys, :account_lockouts] }

  let!(:customer) do
    Onetime::Customer.create!(email: old_address, role: 'customer', verified: true, verified_by: 'email')
  end
  let!(:account_id) do
    db[:accounts].insert(
      email: old_address, external_id: customer.extid, status_id: AuthTestConstants::STATUS_VERIFIED,
    )
  end

  before do
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw) { |message, **| mails << message }
  end

  after do
    (deleted_keys + replaced_keys).each { |table| db[table].where(id: account_id).delete }
    customer.destroy! if customer.exists?
  end

  def add_mailed_keys
    db[:account_password_reset_keys].insert(id: account_id, key: 'old-reset')
    db[:account_email_auth_keys].insert(id: account_id, key: 'old-sign-in')
    db[:account_login_change_keys].insert(id: account_id, key: 'old-change', login: "third-#{run}@change.example.com")
    db[:account_verification_keys].insert(id: account_id, key: 'old-verify')
    db[:account_lockouts].insert(id: account_id, key: 'old-unlock')
  end

  def stored_keys
    (deleted_keys + replaced_keys).to_h { |table| [table, db[table].where(id: account_id).get(:key)] }
  end

  def change_email(to = new_address, **options)
    Auth::Operations::Customers::ChangeEmail.new(
      customer: Onetime::Customer.load(customer.objid), new_email: to, actor: 'cli', dry_run: false, **options,
    ).call
  end

  def expect_old_links_to_be_dead
    keys = stored_keys
    expect(keys.values_at(*deleted_keys)).to all(be_nil)
    keys.values_at(*replaced_keys).each { |key| expect(key.to_s.length).to be >= 40 }
  end

  def json_post(path, **params)
    header 'Content-Type', nil
    header 'Accept', 'application/json'
    get '/auth'
    token = last_response.headers['X-CSRF-Token']
    header 'Content-Type', 'application/json'
    header 'X-CSRF-Token', token if token
    post path, JSON.generate(params.merge(shrimp: token))
    last_response
  end

  def request_reset(login = old_address)
    clear_cookies
    json_post('/auth/reset-password-request', login: login)
  end

  def reset_link_works?
    clear_cookies
    link = mails.last.fetch(:body)[%r{/reset-password/?\?key=(\S+)}, 1] ||
           mails.last.fetch(:body)[/key=([^\s&"]+)/, 1]
    expect(link).not_to be_nil
    password = 'Replacement-password-123'
    json_post('/auth/reset-password', key: link, newp: password, password: password, 'password-confirm': password)
      .status == 200
  end

  # Runs the block once, after the reset request has read the account and
  # before it writes its key.
  def during_reset_request(&block)
    pending = block
    allow_any_instance_of(Auth::Config).to receive(:generate_reset_password_key_value).and_wrap_original do |original, *args|
      now     = pending
      pending = nil
      now&.call
      original.call(*args)
    end
  end

  it 'has a link that works while the address is the same' do
    request_reset

    expect(reset_link_works?).to be(true)
  end

  it 'refuses the password reset link that the old address got', :aggregate_failures do
    request_reset
    expect(mails.size).to eq(1)

    # The account stays verified. An unverified one accepts no reset at all.
    expect(change_email(self_service: true, require_verification: false).status).to eq(:success)

    expect(reset_link_works?).to be(false)
    expect(db[:account_password_hashes].where(id: account_id).count).to eq(0)
  end

  [
    ['an operator', {}],
    ['the owner', { self_service: true, require_verification: false }],
    ['an operator who keeps the account verified', { require_verification: false }],
  ].each do |who, options|
    it "ends every kind of mailed link when #{who} changes the address", :aggregate_failures do
      add_mailed_keys

      expect(change_email(**options).status).to eq(:success)

      expect_old_links_to_be_dead
    end
  end

  it 'mails a link that works to the new address afterwards', :aggregate_failures do
    add_mailed_keys
    change_email(require_verification: false)

    request_reset(new_address)

    expect(mails.last[:to]).to eq([new_address])
    expect(reset_link_works?).to be(true)
  end

  it 'keeps the links in a preview, and when the address is taken', :aggregate_failures do
    add_mailed_keys
    before = stored_keys

    expect(change_email(dry_run: true).status).to eq(:planned)
    holder = db[:accounts].insert(email: new_address, status_id: AuthTestConstants::STATUS_VERIFIED)
    expect(change_email.status).to eq(:email_taken)
    db[:accounts].where(id: holder).delete

    expect(stored_keys).to eq(before)
  end

  it 'keeps the links when only the case of the address is repaired', :aggregate_failures do
    db[:accounts].where(id: account_id).update(email: old_address.sub('old', 'Old'))
    add_mailed_keys
    before = stored_keys

    expect(change_email(old_address, allow_canonicalization: true, require_verification: false).status).to eq(:success)

    expect(db[:accounts].where(id: account_id).get(:email)).to eq(old_address)
    expect(stored_keys).to eq(before)
  end

  it 'ends the links mailed to the new address when the change is rolled back', :aggregate_failures do
    allow_any_instance_of(Onetime::Customer).to receive(:update_in_class_email_index) do
      request_reset(new_address)
      raise Redis::TimeoutError
    end

    result = change_email(self_service: true, require_verification: false)

    expect(result.warnings).to include(:auth_row_rolled_back)
    expect(db[:accounts].where(id: account_id).get(:email)).to eq(old_address)
    expect(mails.last[:to]).to eq([new_address])
    expect(reset_link_works?).to be(false)
  end

  it 'answers as usual and mails nothing when the address cannot be read before the email', :aggregate_failures do
    usual = request_reset("nobody-#{run}@change.example.com")
    # The comparison stands in for the read: a dataset is frozen.
    allow(OT::Utils).to receive(:same_mailbox?).and_raise(Sequel::DatabaseDisconnectError)

    response = request_reset

    expect([response.status, response.body]).to eq([usual.status, usual.body])
    expect(mails).to be_empty
  end

  it 'mails nothing when the address changes while a link is being made', :aggregate_failures do
    during_reset_request { change_email }

    response = request_reset

    expect(response.status).to eq(200)
    expect(JSON.parse(response.body)['success']).to match(/email has been sent/i)
    expect(mails).to be_empty
  end

  it 'ends the links when the doctor writes the address of the customer to the account', :aggregate_failures do
    db[:accounts].where(id: account_id).update(email: "stale-#{run}@change.example.com")
    add_mailed_keys

    Auth::Operations::Customers::Doctor.new(
      customer: Onetime::Customer.load(customer.objid), repair: true, actor: 'cli',
    ).call

    expect(db[:accounts].where(id: account_id).get(:email)).to eq(old_address)
    expect_old_links_to_be_dead
  end
end
