# apps/api/domains/spec/integration/simple/domain_brand_removed_spec.rb
#
# frozen_string_literal: true

# PUT /api/domains/:extid/brand and DELETE /api/domains/:extid/logo for a
# domain removed, or moved to another organization, during the request.
#
# The request loads the domain, then writes the brand settings or the image
# removal together with the record's timestamp, in one transaction that
# first checks the record is still stored for the organization that loaded
# it. A domain removed in between (another request ran Domains::Teardown) is
# not stored again, and no brand or image key is written for it. A domain
# moved in between (an operator ran Domains::Transfer) stays with the
# organization it moved to, and its brand settings and logo are left as
# they are. The reply is a 404: to the organization that sent the request,
# the domain no longer exists. Not a 500, and not a 200 that wrote the
# record back. The request writes the timestamp only, so a field another
# writer stored after the request loaded the record is kept.
#
# Runs through the full Rack::URLMap with a real session (simple auth mode).

require_relative File.join(Onetime::HOME, 'spec', 'integration', 'integration_spec_helper')
require 'onetime/operations/domains/transfer'
require 'tempfile'

RSpec.describe 'Brand update and image removal for a domain removed or moved during the request', type: :integration do
  include Rack::Test::Methods
  include CsrfTestHelpers
  include ConcurrentConfigWriterHelpers

  def app
    @rack_app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  before(:all) do
    Onetime.boot! :test
  end

  let(:test_run_id) { SecureRandom.hex(8) }
  let(:test_password) { 'Test123!@#' }
  let(:moved_to) { [] }

  let!(:owner) do
    customer = Onetime::Customer.new(email: "brand-removed-#{test_run_id}@test.local")

    customer.update_passphrase(test_password)
    customer.verified = 'true'
    customer.role     = 'customer'
    customer.save
    customer
  end

  # Billing is off in the test env, so the organization has the standalone
  # entitlements, custom_branding among them.
  let!(:organization) do
    Onetime::Organization.create!("Brand Removed Org #{test_run_id}", owner, "contact-#{test_run_id}@test.local")
  end

  let!(:domain) { Onetime::CustomDomain.create!("brand-#{test_run_id}.example.com", organization.objid) }

  # The domain goes first: an organization that lists a domain refuses
  # removal.
  after do
    Onetime::CustomDomain.find_by_identifier(domain.identifier)&.destroy!
    moved_to.each { |org| org.destroy! if org.exists? }
    organization.destroy!
    owner.destroy!
  end

  def login_as(customer)
    reset_csrf_token
    csrf_post '/auth/login', { login: customer.email, password: test_password }
    reset_csrf_token
  end

  def update_brand
    csrf_put "/api/domains/#{domain.extid}/brand", { brand: { product_name: 'Acme' } }
    last_response.status
  end

  def remove_logo
    csrf_delete "/api/domains/#{domain.extid}/logo"
    last_response.status
  end

  def upload_logo
    upload_image('logo')
  end

  def upload_image(field)
    Tempfile.create(['domain-logo', '.png']) do |file|
      file.binmode
      file.write(Base64.decode64('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/4e0AAAAASUVORK5CYII='))
      file.flush
      token = ensure_csrf_token
      header 'Content-Type', nil
      header 'Accept', 'application/json'
      header 'X-CSRF-Token', token if token
      post "/api/domains/#{domain.extid}/#{field}",
        { image: Rack::Test::UploadedFile.new(file.path, 'image/png'), shrimp: token }
      last_response.status
    end
  end

  def store_logo
    domain.logo.update(
      'encoded' => Base64.strict_encode64('logo'), 'filename' => 'logo.png', 'content_type' => 'image/png',
    )
  end

  def destination
    other = Onetime::Organization.new(display_name: "Brand Moved Org #{test_run_id}").tap(&:save)
    moved_to << other
    other
  end

  def transfer_to(other)
    Onetime::Operations::Domains::Transfer.new(
      domain: Onetime::CustomDomain.find_by_identifier(domain.identifier),
      to_org: other,
      actor: 'spec',
      dry_run: false,
    ).call
  end

  # Moves the domain to another organization with Domains::Transfer (as the
  # colonel endpoint and the CLI do) right after the request loads it, so
  # the request goes on with a copy that names the old organization.
  #
  # @return [Onetime::Organization] the organization the domain moved to
  def move_after_the_request_loads_the_domain
    other = destination
    moved = false
    allow(Onetime::CustomDomain).to receive(:find_by_extid).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs).tap do
        next if moved

        moved = true
        transfer_to(other)
      end
    end
    other
  end

  # Stored org_id, owners entry, and whether each organization lists the
  # domain.
  def stored_owner(other)
    id = domain.identifier
    [Onetime::CustomDomain.find_by_identifier(id).org_id, Onetime::CustomDomain.owners.get(id),
     other.domains.members.include?(id), organization.domains.members.include?(id)]
  end

  def error_message
    JSON.parse(last_response.body)['error']
  end

  before { login_as(owner) }

  it 'updates the brand of a stored domain (control)' do
    expect(update_brand).to eq(200)
  end

  it 'answers 404 and does not store the domain again when it is removed during the request', :aggregate_failures do
    # Runs after the request loaded the domain and before it saves it.
    allow(Onetime::CustomDomain::BrandSettings).to receive(:validate!).and_wrap_original do |original, *args|
      Onetime::CustomDomain.find_by_identifier(domain.identifier).destroy!
      original.call(*args)
    end

    expect(update_brand).to eq(404)
    expect(error_message).to eq('The custom domain no longer exists')
    expect(domain.exists?).to be(false)
  end

  it 'answers 404 and leaves the domain and its brand with the organization it moved to during the request',
    :aggregate_failures do
    domain.brand['product_name'] = 'Before'
    other                        = move_after_the_request_loads_the_domain

    expect(update_brand).to eq(404)
    expect(error_message).to eq('The custom domain no longer exists')
    expect(stored_owner(other)).to eq([other.objid, other.objid, true, false])
    expect(Onetime::CustomDomain.find_by_identifier(domain.identifier).brand['product_name']).to eq('Before')
  end

  it 'removes the logo of a stored domain (control)', :aggregate_failures do
    store_logo

    expect(remove_logo).to eq(200)
    expect(domain.logo.key?('encoded')).to be(false)
  end

  it 'answers 404 and keeps the logo of a domain moved to another organization during the request',
    :aggregate_failures do
    store_logo
    other = move_after_the_request_loads_the_domain

    expect(remove_logo).to eq(404)
    expect(error_message).to eq('The custom domain no longer exists')
    expect(stored_owner(other)).to eq([other.objid, other.objid, true, false])
    expect(domain.logo.key?('encoded')).to be(true)
  end

  # Stores a passing check on the record right after the request loads it,
  # as a verification that finished in between would.
  def verify_after_the_request_loads_the_domain
    verified = false
    allow(Onetime::CustomDomain).to receive(:find_by_extid).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs).tap do
        next if verified

        verified                      = true
        current                       = Onetime::CustomDomain.find_by_identifier(domain.identifier)
        current.ownership_verified    = true
        current.verified_confirmed_at = 1_700_000_000
        current.save_fields(:ownership_verified, :verified_confirmed_at)
      end
    end
  end

  def stored_ownership
    current = Onetime::CustomDomain.find_by_identifier(domain.identifier)
    [current.ownership_verified, current.verified_confirmed_at]
  end

  # Runs the block as a concurrent writer when the request reads a related
  # key (brand, logo) of the domain it loaded: at read number +from+ and for
  # +times+ reads. The brand update first reads `brand` when it writes it;
  # the image removal reads `logo` once to see that an image exists, then
  # when it deletes it.
  def before_related_write(name, from: 1, times: 1, &)
    reads = 0
    allow(Onetime::CustomDomain).to receive(:find_by_extid).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs).tap do |loaded|
        allow(loaded).to receive(name).and_wrap_original do |related|
          reads += 1
          as_concurrent_writer(&) if reads.between?(from, from + times - 1)
          related.call
        end
      end
    end
  end

  def change_strategy_concurrently
    current                     = Onetime::CustomDomain.find_by_identifier(domain.identifier)
    current.validation_strategy = 'caddy_on_demand'
    current.save_fields(:validation_strategy)
  end

  it 'keeps a check result stored after the brand update loaded the domain', :aggregate_failures do
    verify_after_the_request_loads_the_domain

    expect(update_brand).to eq(200)
    expect(stored_ownership).to eq([true, 1_700_000_000])
    expect(domain.brand['product_name']).to eq('Acme')
  end

  it 'keeps a check result stored after the image removal loaded the domain', :aggregate_failures do
    store_logo
    verify_after_the_request_loads_the_domain

    expect(remove_logo).to eq(200)
    expect(stored_ownership).to eq([true, 1_700_000_000])
    expect(domain.logo.key?('encoded')).to be(false)
  end

  def stored_updated
    Onetime::CustomDomain.find_by_identifier(domain.identifier).updated.to_i
  end

  it 'stores the time of a brand update on the record', :aggregate_failures do
    domain.updated = 1_600_000_000
    domain.save_fields(:updated)

    expect(update_brand).to eq(200)
    expect(stored_updated).to be > 1_600_000_000
  end

  it 'stores the time of an image removal on the record', :aggregate_failures do
    store_logo
    domain.updated = 1_600_000_000
    domain.save_fields(:updated)

    expect(remove_logo).to eq(200)
    expect(stored_updated).to be > 1_600_000_000
  end

  it 'answers 404 and leaves the brand alone when the domain moves just before the brand write',
    :aggregate_failures do
    domain.brand['product_name'] = 'Before'
    other                        = destination
    before_related_write(:brand) { transfer_to(other) }

    expect(update_brand).to eq(404)
    expect(error_message).to eq('The custom domain no longer exists')
    expect(stored_owner(other)).to eq([other.objid, other.objid, true, false])
    expect(domain.brand.hgetall).to eq('product_name' => 'Before')
  end

  it 'answers 404 and writes no brand for a domain removed just before the brand write', :aggregate_failures do
    before_related_write(:brand) { Onetime::CustomDomain.find_by_identifier(domain.identifier).destroy! }

    expect(update_brand).to eq(404)
    expect(domain.exists?).to be(false)
    expect(domain.brand.hgetall).to be_empty
  end

  it 'answers 404 and keeps the logo of a domain moved just before the image is deleted', :aggregate_failures do
    store_logo
    other = destination
    before_related_write(:logo, from: 2) { transfer_to(other) }

    expect(remove_logo).to eq(404)
    expect(error_message).to eq('The custom domain no longer exists')
    expect(stored_owner(other)).to eq([other.objid, other.objid, true, false])
    expect(domain.logo.key?('encoded')).to be(true)
  end

  it 'writes the brand when another field of the record changes just before the brand write',
    :aggregate_failures do
    before_related_write(:brand) { change_strategy_concurrently }

    expect(update_brand).to eq(200)
    expect(domain.brand['product_name']).to eq('Acme')
    expect(Onetime::CustomDomain.find_by_identifier(domain.identifier).validation_strategy).to eq('caddy_on_demand')
  end

  it 'reports a conflict and writes no brand when the record changes at every attempt', :aggregate_failures do
    updated = 1_600_000_000
    before_related_write(:brand, times: Onetime::CustomDomain::IdentityGuard::ATTEMPTS) do
      current         = Onetime::CustomDomain.find_by_identifier(domain.identifier)
      current.updated = (updated += 1)
      current.save_fields(:updated)
    end

    expect(update_brand).to eq(422)
    expect(JSON.parse(last_response.body)['error_type']).to eq('conflict')
    expect(domain.brand.hgetall).to be_empty
  end

  it 'reports a conflict and keeps the logo when the record changes at every attempt', :aggregate_failures do
    store_logo
    updated = 1_600_000_000
    before_related_write(:logo, from: 2, times: Onetime::CustomDomain::IdentityGuard::ATTEMPTS) do
      current         = Onetime::CustomDomain.find_by_identifier(domain.identifier)
      current.updated = (updated += 1)
      current.save_fields(:updated)
    end

    expect(remove_logo).to eq(422)
    expect(JSON.parse(last_response.body)['error_type']).to eq('conflict')
    expect(domain.logo.key?('encoded')).to be(true)
  end

  it 'refuses a logo upload after the domain moves during image processing', :aggregate_failures do
    store_logo
    old_logo = domain.logo.hgetall
    other = move_after_the_request_loads_the_domain

    expect(upload_logo).to eq(404)
    expect(stored_owner(other)).to eq([other.objid, other.objid, true, false])
    expect(domain.logo.hgetall).to eq(old_logo)
  end

  it 'leaves no logo after the domain is removed during image processing', :aggregate_failures do
    removed = false
    allow(Onetime::CustomDomain).to receive(:find_by_extid).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs).tap do
        next if removed

        removed = true
        Onetime::CustomDomain.find_by_identifier(domain.identifier).destroy!
      end
    end

    expect(upload_logo).to eq(404)
    expect(domain.exists?).to be(false)
    expect(domain.logo.hgetall).to be_empty
  end

  it 'omits unknown dimensions from an icon response and clears the old dimensions', :aggregate_failures do
    domain.icon.update('width' => 32, 'height' => 32, 'ratio' => 1)
    allow(FastImage).to receive(:size).and_return(nil)

    expect(upload_image('icon')).to eq(200)
    record = JSON.parse(last_response.body).fetch('record')
    expect(record).to include('content_type' => 'image/png')
    expect(record.slice('width', 'height', 'ratio')).to be_empty
    expect(domain.icon.values_at('width', 'height', 'ratio').compact).to be_empty
  end

  it 'reports a conflict and leaves the logo alone while the name lease is busy', :aggregate_failures do
    lock  = Onetime::CustomDomain.vhost_lock(domain.display_domain)
    token = lock.acquire(ttl: 60)
    expect(token).to be_truthy

    expect(upload_logo).to eq(422)
    expect(JSON.parse(last_response.body)['error_type']).to eq('conflict')
    expect(domain.logo.hgetall).to be_empty
  ensure
    lock.release(token) if token
  end

  # Run the competing operation on a separate connection after the
  # ownership check, just before the upload queues the image commands.
  def before_logo_write(&)
    attempted = false
    allow(Onetime::CustomDomain).to receive(:find_by_extid).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs).tap do |loaded|
        allow(loaded).to receive(:logo).and_wrap_original do |logo|
          unless attempted
            attempted = true
            as_concurrent_writer(&)
          end
          logo.call
        end
      end
    end
  end

  it 'does not overwrite the new owner\'s logo after the upload loses its lease', :aggregate_failures do
    other = destination
    lock  = Onetime::CustomDomain.vhost_lock(domain.display_domain)
    before_logo_write do
      lock.dbclient.del(lock.dbkey)
      transfer_to(other)
      domain.logo.update('encoded' => 'replacement', 'encoded_favicon' => 'new cache')
    end

    expect(upload_logo).to eq(404)
    expect(stored_owner(other)).to eq([other.objid, other.objid, true, false])
    expect(domain.logo.hgetall).to eq('encoded' => 'replacement', 'encoded_favicon' => 'new cache')
  end

  it 'returns the committed upload when another owner replaces it before the final lease check', :aggregate_failures do
    other = destination
    lock  = Onetime::CustomDomain.vhost_lock(domain.display_domain)
    allow(Onetime::CustomDomain).to receive(:find_by_extid).and_wrap_original do |load, *args, **kwargs|
      load.call(*args, **kwargs).tap do |loaded|
        allow(loaded).to receive(:save_uploaded_image).and_wrap_original do |save, *fields, **options|
          save.call(*fields, **options).tap do
            lock.dbclient.del(lock.dbkey)
            transfer_to(other)
            domain.logo.update('encoded' => 'replacement', 'filename' => 'replacement.png')
          end
        end
      end
    end

    expect(upload_logo).to eq(200)
    expect(JSON.parse(last_response.body).dig('record', 'filename')).to start_with('domain-logo')
    expect(domain.logo['filename']).to eq('replacement.png')
  end

  it 'does not recreate a removed logo when teardown overtakes the upload', :aggregate_failures do
    store_logo
    lock = Onetime::CustomDomain.vhost_lock(domain.display_domain)
    before_logo_write do
      lock.dbclient.del(lock.dbkey)
      Onetime::CustomDomain.find_by_identifier(domain.identifier).destroy!
    end

    expect(upload_logo).to eq(404)
    expect(domain.exists?).to be(false)
    expect(domain.logo.hgetall).to be_empty
  end

  it 'does not write after a lease change even when the owner stays the same', :aggregate_failures do
    domain.logo['encoded_favicon'] = 'cached'

    lock = Onetime::CustomDomain.vhost_lock(domain.display_domain)
    before_logo_write { lock.dbclient.set(lock.dbkey, 'successor', ex: 60) }

    expect(upload_logo).to eq(422)
    expect(JSON.parse(last_response.body)['error_type']).to eq('conflict')
    expect(domain.logo.hgetall).to eq('encoded_favicon' => 'cached')
    expect(lock.dbclient.get(lock.dbkey)).to eq('successor')
  ensure
    lock.release('successor')
  end

  it 'blocks a transfer between the image ownership check and hash writes', :aggregate_failures do
    other   = destination
    blocked = false
    before_logo_write do
      transfer_to(other)
    rescue Onetime::Operations::Domains::Transfer::Busy
      blocked = true
    end

    expect(upload_logo).to eq(200)
    expect(blocked).to be(true)
    expect(stored_owner(other)).to eq([organization.objid, organization.objid, false, true])
    expect(domain.logo['favicon_source']).to eq('user_upload')
  end

  it 'preserves a validation strategy changed after the upload loaded the domain', :aggregate_failures do
    changed = false
    allow(Onetime::CustomDomain).to receive(:find_by_extid).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs).tap do
        next if changed

        changed = true
        current = Onetime::CustomDomain.find_by_identifier(domain.identifier)
        current.validation_strategy = 'caddy_on_demand'
        current.save_fields(:validation_strategy)
      end
    end

    expect(upload_logo).to eq(200)
    expect(Onetime::CustomDomain.find_by_identifier(domain.identifier).validation_strategy).to eq('caddy_on_demand')
  end
end
