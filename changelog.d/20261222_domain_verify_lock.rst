Fixed
-----

- A custom domain check that overlaps another change to the same domain
  (a second check, the refresh job, a removal or a transfer) now stores its
  TXT record result. Before, the result was dropped while the response
  still reported the TXT record as validated.
- A custom domain check that loses its lock just after saving now reports
  the result it stored, not a failed check. The demotion count of a bulk
  run and the favicon fetch follow the stored result.
