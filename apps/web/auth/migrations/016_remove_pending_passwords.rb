# frozen_string_literal: true

# Does nothing, on purpose. The 0.27.1 release candidates deleted the password
# hashes of unverified accounts here, which made an upgrade delete data with no
# way back. That is now a command an operator runs when they choose to:
# `bin/ots customers clear-pending-passwords`
# (Auth::Operations::Customers::ClearPendingPasswords).
#
# The file stays because databases that ran it record schema version 16, and
# the migrator refuses a database whose version is higher than its files.
Sequel.migration do
  up do
    # Nothing to change.
  end

  down do
    # Nothing to change.
  end
end
