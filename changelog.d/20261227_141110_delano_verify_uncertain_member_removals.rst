Fixed
-----

- When a member removal reply is lost, Members checks the current list
  before offering to remove the same person again. If the check fails,
  Retry reloads the list. (#4568)
