Security
--------

- An account whose password is still stored from simple mode is now asked for
  it before its password is changed, a passkey is added or removed or the
  account is closed, also when MFA is off. Before, an install in full mode
  with MFA off, the default, did not ask such an account for its password, so
  a session was enough for these changes. The account settings now treat such
  an account as one that has a password. Concerns installs that moved from
  simple to full mode, for people who have not signed in with their password
  since and are signed in by an emailed link, SSO or a passkey. An account
  without any password is not asked, as before. (!5450)
