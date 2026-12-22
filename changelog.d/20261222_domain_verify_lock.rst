Fixed
-----

- A custom domain check that overlaps another change to the same domain
  (a second check, the refresh job, a removal or a transfer) now stores its
  TXT record result. Before, the result was dropped while the response
  still reported the TXT record as validated.
- A custom domain check that loses its lock just after saving now reports
  the result it stored, not a failed check. The demotion count of a bulk
  run and the favicon fetch follow the stored result.
- A custom domain stored with a name that cannot be a DNS name (blank, or
  with an over-long label) can be removed, transferred and checked again.
  These operations raised an error for such a record.
