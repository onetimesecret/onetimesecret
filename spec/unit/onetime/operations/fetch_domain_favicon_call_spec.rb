# spec/unit/onetime/operations/fetch_domain_favicon_call_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'securerandom'
require 'onetime/operations/fetch_domain_favicon'
require 'onetime/operations/domains/transfer'

# A favicon fetch loads the domain, marks it processing, fetches from the
# tenant host (seconds), then records the outcome with save_fields. A domain
# removed during the fetch is not stored again by that write: no hash of
# favicon fields alone, no instances entry. The fetch ends as for a domain
# that did not load (not_found), so the worker acks instead of sending the
# message to the DLQ.
#
# A domain moved to another organization during the fetch is refused those
# writes as well, and the fetch ends the same way. The record still exists,
# so its icon is kept.
#
# Real datastore: the examples compare what is stored afterwards.
RSpec.describe Onetime::Operations::FetchDomainFavicon, '#call', :datastore do
  let(:model) { Onetime::CustomDomain }
  let(:suffix) { SecureRandom.hex(4) }
  let(:org) { Onetime::Organization.new(display_name: "Favicon removed #{suffix}").tap(&:save) }
  let(:fetcher) { instance_double(Onetime::Http::SafeFetch) }
  let(:domain) { model.create!("favicon-removed-#{suffix}.com", org.objid) }
  let(:moved_to) { [] }
  # A valid 16x16 PNG header (FastImage reads :png, [16, 16]).
  let(:png) do
    "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x10\x00\x00\x00\x10\x08\x06\x00\x00\x00\x1f\xf3\xffa".b
  end

  # The domain goes first: an organization that lists a domain refuses
  # removal.
  after do
    model.find_by_identifier(domain.identifier)&.destroy!
    model.instances.remove(domain.identifier)
    moved_to.each { |other| other.destroy! if other.exists? }
    org.destroy! if org.exists?
  end

  # Domains::Transfer, as the colonel endpoint and the CLI run it.
  #
  # @return [Onetime::Organization] the organization the domain moved to
  def move_domain
    other = Onetime::Organization.new(display_name: "Favicon moved #{suffix}").tap(&:save)
    moved_to << other
    Onetime::Operations::Domains::Transfer.new(
      domain: model.find_by_identifier(domain.identifier), to_org: other, actor: 'spec', dry_run: false,
    ).call
    other
  end

  # No icon anywhere: the outcome write is record_none_found.
  def remove_during_fetch
    allow(fetcher).to receive(:get_image) do
      model.find_by_identifier(domain.identifier)&.destroy!
      raise Onetime::Http::SafeFetch::Error, 'no icon'
    end
    allow(fetcher).to receive(:get_html).and_raise(Onetime::Http::SafeFetch::Error, 'no page')
  end

  it 'stores nothing and reports the domain not found', :aggregate_failures do
    remove_during_fetch

    result = described_class.new(domain_id: domain.identifier, fetcher: fetcher).call

    expect([model.dbclient.exists(domain.dbkey), model.instances.member?(domain.identifier)]).to eq([0, false])
    expect(result.not_found).to be(true)
  end

  # The icon is found: write_icon stores it before record_success is
  # refused, so the icon hash is deleted again.
  it 'leaves no icon behind for a domain removed during a fetch that found one', :aggregate_failures do
    allow(fetcher).to receive(:get_image) do |url|
      model.find_by_identifier(domain.identifier)&.destroy!
      Onetime::Http::SafeFetch::Result.new(body: png, content_type: 'image/png', final_url: url)
    end

    result = described_class.new(domain_id: domain.identifier, fetcher: fetcher).call

    expect([model.dbclient.exists(domain.icon.dbkey), model.dbclient.exists(domain.dbkey)]).to eq([0, 0])
    expect([result.not_found, model.instances.member?(domain.identifier)]).to eq([true, false])
  end

  # write_icon stored the icon on the record, which still exists under the
  # organization it moved to.
  it 'keeps the icon it found for a domain moved to another organization during the fetch', :aggregate_failures do
    moved = []
    allow(fetcher).to receive(:get_image) do |url|
      moved << move_domain
      Onetime::Http::SafeFetch::Result.new(body: png, content_type: 'image/png', final_url: url)
    end

    result = described_class.new(domain_id: domain.identifier, fetcher: fetcher).call

    expect([model.dbclient.exists(domain.icon.dbkey), model.find_by_identifier(domain.identifier).org_id])
      .to eq([1, moved.first&.objid])
    expect(result.not_found).to be(true)
  end

  # The first write (mark_processing) is refused. The icon a forced fetch
  # would have replaced is the moved record's, and stays.
  it 'keeps the icon of a domain moved to another organization before the fetch wrote anything', :aggregate_failures do
    domain.icon.update('encoded' => 'aWNvbg==', 'filename' => 'favicon.png', 'favicon_source' => 'auto_fetch')
    stale = model.find_by_identifier(domain.identifier)
    other = move_domain
    allow(fetcher).to receive_messages(get_image: nil, get_html: '')

    result = described_class.new(domain_id: domain.identifier, fetcher: fetcher, custom_domain: stale, force: true).call

    expect([domain.icon['filename'], model.find_by_identifier(domain.identifier).org_id])
      .to eq(['favicon.png', other.objid])
    expect(result.not_found).to be(true)
  end

  it 'records the outcome of a fetch for a domain that stays stored (control)' do
    allow(fetcher).to receive_messages(get_image: nil, get_html: '')

    described_class.new(domain_id: domain.identifier, fetcher: fetcher).call

    expect(model.find_by_identifier(domain.identifier).favicon_fetched).to be(false)
  end
end
