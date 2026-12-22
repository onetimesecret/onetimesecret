Fixed
-----

- A sender DNS check now reports a timeout on a record whose lookup no
  nameserver answered. Such a lookup was reported as a missing record, so
  the timeout explanation on the record's row never appeared.
- A sender provider check that ends without an answer, such as a provider
  API error, keeps the provider status and DNS record states stored from
  the last answer. It replaced them with an error status and no records.
