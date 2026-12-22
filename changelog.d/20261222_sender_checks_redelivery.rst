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
- Email rejected after repeated unfinished deliveries (a worker that was
  killed each time) is no longer discarded by the DLQ email consumer. It
  stays in the email DLQ, counted as ``lease_refused`` in the consumer's
  log, until an operator replays or discards it.
- Changing a sender address now clears the stored DNS and provider check
  outcomes along with the verification status. They were kept, so a check
  that closed later could count the previous address's results.
- A sender config is derived as verified only when both its DNS check and
  its provider check completed. A passing result stored by an earlier
  check no longer counts beside a check that did not finish.
