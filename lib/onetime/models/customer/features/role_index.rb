# lib/onetime/models/customer/features/role_index.rb
#
# frozen_string_literal: true

module Onetime::Customer::Features
  # Role-based indexing using Familia's multi_index feature.
  # Provides O(1) lookup of customers by role value.
  #
  # Redis keys: customer:role_index:{role_value}
  # Example: customer:role_index:colonel
  #
  # Usage:
  #   Customer.find_all_by_role('colonel')  # => [Customer, ...]
  #   Customer.role_index_for('colonel')    # => Familia::UnsortedSet
  #   Customer.colonel_count                # => Integer
  #
  module RoleIndex
    def self.included(base)
      OT.ld "[features] #{base}: #{name}"

      base.extend ClassMethods
      base.include InstanceMethods

      # Class-level multi-value index on role field
      # Creates UnsortedSet per role value (customer:role_index:colonel, etc.)
      # Provides find_all_by_role, sample_from_role, role_index_for
      base.multi_index :role, :role_index
    end

    module ClassMethods
      # Find first colonel by join date (oldest)
      # @return [Customer, nil]
      def find_first_colonel
        colonels = find_all_by_role('colonel')
        return nil if colonels.empty?

        colonels.min_by { |c| c.joined.to_i }
      end

      # List all colonels ordered by join date
      # @return [Array<Customer>]
      def list_colonels
        find_all_by_role('colonel').sort_by { |c| c.joined.to_i }
      end

      # Count colonels without loading objects
      # @return [Integer]
      def colonel_count
        role_index_for('colonel').size
      end
    end

    module InstanceMethods
      # Override save to handle role field changes
      # multi_index auto-adds to new role's index on save, but does NOT
      # auto-remove from old role's index, so we handle that explicitly.
      def save(**)
        # Track previous role for index update (nil for a new record)
        previous_role = stored_role
        result        = super

        leave_previous_role_index(previous_role) if result
        result
      end

      # The same for a write of named fields, when the role is one of them.
      def save_fields(*names, **)
        return super unless names.any? { |name| name.to_sym == :role }

        previous_role = stored_role
        result        = super

        leave_previous_role_index(previous_role)
        result
      end

      # Override destroy to clean up role index
      def destroy!
        remove_from_class_role_index if role
        super
      end

      private

      # The role in the datastore, whatever this instance has loaded or set.
      # @return [String, nil]
      def stored_role
        raw_role = dbclient.hget(dbkey, 'role')
        raw_role ? JSON.parse(raw_role) : nil
      end

      # If the role changed, remove the customer from the old role's index.
      # The write itself already added it to the new one.
      def leave_previous_role_index(previous_role)
        return if previous_role.nil? || previous_role == role.to_s

        update_in_class_role_index(previous_role)
      end
    end

    Familia::Base.add_feature self, :role_index
  end
end
