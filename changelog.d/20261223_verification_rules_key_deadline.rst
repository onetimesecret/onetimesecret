Security
--------

- In full auth mode the link in a verification email now has a deadline of its
  own: ``AUTH_UNVERIFIED_ACCOUNT_TTL`` after it was sent, or seven days when
  that setting is ``0``. Before, the link of an account that does not expire
  worked for as long as the account was unverified. (!5228)

Changed
-------

- In full auth mode a resend replaces the previous verification link when the
  new email is queued or sent. The previous link keeps working until its
  deadline if a resend is rate limited, if the address is on the email
  suppression list, or if synchronous delivery fails. Resending does not
  extend the account's lifetime. Expired accounts receive no email. (!5228)
- After an upgrade in full auth mode, a verification link that is older than
  the period above no longer works, and a person who follows it is offered a
  resend. Newer links keep working. No migration is needed. (!5228)
- In full auth mode, when a resend is sent without the job queue and delivery
  fails, that is now logged as ``verify_account_resend_delivery_failed``
  (logger ``Auth``) with the cause. It was ``Fallback email delivery failed``
  (logger ``Jobs``). Update log alerts that match on it. (!5228)
