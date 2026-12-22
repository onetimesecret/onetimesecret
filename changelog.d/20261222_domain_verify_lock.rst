Fixed
-----

- A custom domain check that overlaps another change to the same domain
  (for example a second check or the refresh job) now stores its TXT
  record result. Before, the result was dropped while the response still
  reported the TXT record as validated. A transfer, or another check with
  a different result, that saves the record afterwards still replaces it.
  Such a check does not read the virtual host status; the JSON output of
  ``bin/ots domains verify`` says so in a new ``vhost_check_skipped``
  field.
- A custom domain check that loses its lock just after saving now reports
  the result it stored, not a failed check. The demotion count of a bulk
  run and the favicon fetch follow the stored result.
- A custom domain stored with a name that cannot be a DNS name (blank, or
  with an over-long label) can be removed, transferred and checked again.
  These operations raised an error for such a record.
- Removing or transferring a custom domain no longer answers that the
  domain is gone when the datastore read fails. The error is reported, and
  nothing is changed.
- A damaged custom domain record with no domain name field can be removed
  and transferred by its organization. It was reported as moved or removed.
- Removing a custom domain from the admin console answers with a conflict,
  not a server error, when another change to the domain takes its lock
  during the removal. The message says whether the domain was removed.
