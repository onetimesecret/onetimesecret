Security
--------

- In full auth mode the link in a verification email now has a deadline of its
  own: ``AUTH_UNVERIFIED_ACCOUNT_TTL`` after it was sent, or seven days when
  that setting is ``0``. Before, the link of an account that does not expire
  worked for as long as the account was unverified. (!5228)

Changed
-------

- A resend of the verification email sends a new link, and the link sent before
  stops working. A resend held back because the address already got its email
  for the period leaves the earlier link working. A resend does not extend the
  period after which an unverified account is removed, and sends nothing for an
  account that is past it. (!5228)
- After an upgrade, a verification link that is older than the period above no
  longer works, and a person who follows it is offered a resend. Newer links
  keep working. No migration is needed. (!5228)
