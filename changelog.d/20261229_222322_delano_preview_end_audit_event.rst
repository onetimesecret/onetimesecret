Fixed
-----

- When a plan preview ends because the account of the session is not a
  mailbox-verified colonel any more, the audit log now records it as
  ``entitlement_preview.end``, with the account, the plan of the preview and
  the reason (``role_removed``, ``mailbox_unverified`` or
  ``account_missing``). Before, only a log line recorded it. The event is in
  the security trail of the audit log, which keeps the newest 1,000 events
  for 7 days. The ``entitlement_preview`` filter of the admin console shows
  it with the set and clear events. (!5521)
