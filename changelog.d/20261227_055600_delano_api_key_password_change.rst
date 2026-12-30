Security
--------

- Changing or resetting a password now removes the account's API key, as it
  already ends the account's other sessions and its API bearer tokens.
  Before, a key that was read or made while someone else had access to the
  account kept working after the password was changed. An account that uses
  the API makes a new key in the account settings after a password change or
  reset (``bin/ots apitoken`` on a self-hosted install). Requests with the old
  key are refused like any unknown key: ``401``, or ``404`` from API v1. An
  organization deletion now writes only the default workspace pointer of its
  members, so it cannot write the old key back when it began before the
  password changed. (!5376)
