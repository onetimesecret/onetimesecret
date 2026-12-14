# spec/unit/onetime/operations/fetch_domain_favicon_removed_domain_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'securerandom'
require 'onetime/operations/fetch_domain_favicon'

# A favicon fetch loads the domain, marks it processing, fetches from the
# tenant host (seconds), then records the outcome with save_fields. A domain
# removed during the fetch is not stored again by that write: no hash of
# favicon fields alone, no instances entry. The fetch ends as for a domain
# that did not load (not_found), so the worker acks instead of sending the
# message to the DLQ.
#
# Real datastore: the examples compare what is stored afterwards.
RSpec.describe Onetime::Operations::FetchDomainFavicon, 'for a domain removed during the fetch', :datastore do
  let(:model) { Onetime::CustomDomain }
  let(:suffix) { SecureRandom.hex(4) }
  let(:org) { Onetime::Organization.new(display_name: "Favicon removed #{suffix}").tap(&:save) }
  let(:fetcher) { instance_double(Onetime::Http::SafeFetch) }
  let(:domain) { model.create!("favicon-removed-#{suffix}.com", org.objid) }

  after do
    model.find_by_identifier(domain.identifier)&.destroy!
    model.instances.remove(domain.identifier)
    org.destroy! if org.exists?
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

  it 'records the outcome of a fetch for a domain that stays stored (control)' do
    allow(fetcher).to receive_messages(get_image: nil, get_html: '')

    described_class.new(domain_id: domain.identifier, fetcher: fetcher).call

    expect(model.find_by_identifier(domain.identifier).favicon_fetched).to be(false)
  end
end
