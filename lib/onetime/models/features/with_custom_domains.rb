# lib/onetime/models/features/with_custom_domains.rb
#
# frozen_string_literal: true

module Onetime
  module Models
    module Features
      module WithCustomDomains
        Familia::Base.add_feature self, :with_custom_domains

        def self.included(base)
          OT.ld "[features] #{base}: #{name}"
          base.extend ClassMethods
          base.include InstanceMethods

          base.class_hashkey :domains
          base.sorted_set :custom_domains, suffix: 'custom_domain'
        end

        module ClassMethods
        end

        module InstanceMethods
          # The custom domains this customer may use, across the organizations
          # they belong to. Domains are owned by organizations, and each
          # organization contributes only the domains the customer's membership
          # there can access: none without an active membership, all of them
          # for an org-scoped membership, and only the scoped domain for a
          # domain-scoped one (OrganizationMembership#can_access_domain?).
          # Archived organizations contribute none, as OrganizationLoader,
          # ListOrganizations and GetPermissions skip them.
          #
          # Feeds the bootstrap custom_domains list (DomainSerializer) and the
          # domain-context check (Account::UpdateDomainContext). Memberships
          # are read through the request's MembershipSnapshot, once per
          # organization.
          #
          # @return [Array<Onetime::CustomDomain>]
          def custom_domains_list
            snapshot = Onetime::MembershipSnapshot.for(self)
            snapshot.organizations.flat_map do |org|
              next [] if org.archived?

              membership = snapshot.membership(org)
              next [] unless membership&.active?

              org.list_domains.select { |domain| membership.can_access_domain?(domain) }
            rescue StandardError => ex
              OT.le "[custom_domains_list] Error loading domains for org #{org.objid}: #{ex.message}"
              []
            end.compact.uniq
          end

          def add_custom_domain(obj)
            # Domains are now managed at the organization level
            # Add to the customer's primary organization
            org = organization_instances.first
            if org
              OT.ld "[add_custom_domain] adding #{obj} to organization #{org.objid}"
              org.add_domain(obj)
            else
              OT.le "[add_custom_domain] Customer #{custid} has no organization"
              false
            end
          end

          def remove_custom_domain(obj)
            # Domains are now managed at the organization level
            # Remove from the customer's organization(s)
            organization_instances.each do |org|
              OT.ld "[remove_custom_domain] removing #{obj} from organization #{org.objid}"
              org.remove_domain(obj)
            end
          end
        end
      end
    end
  end
end
