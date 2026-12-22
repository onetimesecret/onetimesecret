Fixed
-----

- A sender DNS check now reports a timeout on a record whose lookup no
  nameserver answered. Such a lookup was reported as a missing record, so
  the timeout explanation on the record's row never appeared.
