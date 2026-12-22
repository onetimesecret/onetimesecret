Fixed
-----

- A custom domain check that overlaps another change to the same domain
  (a second check, the refresh job, a removal or a transfer) now stores its
  TXT record result. Before, the result was dropped while the response
  still reported the TXT record as validated.
