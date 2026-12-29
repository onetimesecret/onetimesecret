Security
--------

- The incoming secrets rate limit counts per recipient only for a configured
  recipient. Before, any recipient value in a request, of any length, got its
  own counter in the datastore. Submissions with an unknown recipient still
  count against the client address. (!5483)

- In simple authentication mode, the sign-in rate limit uses at most the first
  320 characters of the submitted login for its counters and log lines. Before,
  there was no limit on the length. (!5483)
