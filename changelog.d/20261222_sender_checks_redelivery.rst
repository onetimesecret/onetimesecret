Fixed
-----

- A sender DNS check now reports a timeout on a record whose lookup no
  nameserver answered. Such a lookup was reported as a missing record, so
  the timeout explanation on the record's row never appeared.
- A sender provider check that ends without an answer, such as a provider
  API error, keeps the provider status and DNS record states stored from
  the last answer. It replaced them with an error status and no records.
- A sender DNS or provider check whose queue message is rejected after
  repeated unfinished deliveries now ends as failed, with a note to run
  the check again. The check stayed in progress, and the sender config
  kept reading as pending.
