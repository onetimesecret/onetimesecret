# frozen_string_literal: true

# Pending accounts now choose a password at verification. Clear their
# earlier hashes and leave verified accounts unchanged. This data change
# is irreversible.
Sequel.migration do
  up do
    pending_ids = self[:accounts].where(status_id: 1).select(:id)
    self[:account_password_hashes].where(id: pending_ids).delete
  end

  down do
    # Password hashes removed for pending accounts cannot be restored.
  end
end
