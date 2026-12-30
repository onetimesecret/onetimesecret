Fixed
-----

- When a role change reply is lost, Members checks the current role
  before suggesting a retry. If that check fails, Retry reloads the
  member list. (#4568)
