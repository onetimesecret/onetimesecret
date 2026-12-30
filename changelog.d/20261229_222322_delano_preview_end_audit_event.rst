Fixed
-----

- When a plan preview ends because the account of the session is not a
  mailbox-verified colonel any more, the audit log now records it as
  ``entitlement_preview.end``, with the account, the plan of the preview and
  the reason (``role_removed``, ``mailbox_unverified`` or
  ``account_missing``). Before, only a log line recorded it. The event is in
  the operator trail of the audit log, with the set and clear events, and the
  ``entitlement_preview`` filter of the admin console shows the three
  together. (!5521)
