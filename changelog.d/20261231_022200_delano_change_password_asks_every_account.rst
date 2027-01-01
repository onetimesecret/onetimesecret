Security
--------

- In full authentication mode, ``POST /auth/change-password`` now asks every
  account for the current password. An account without a password, such as one
  opened by SSO, cannot use that route to set its first one. It uses the link
  that is mailed to its address, as **Settings > Security > Set password**
  already does. Accounts that have a password see no change. (!5588)
