Fixed
-----

- A sender domain validation now tries a DNS lookup that no nameserver
  answered up to three times, waiting five seconds for each nameserver,
  and logs it as a timeout. It was read as a missing record after one
  attempt of over a minute, and a validation that uses the DNS cache kept
  that answer for ten minutes.
- A sender check message left over from an earlier check request no longer
  puts a newer request's check back to in progress when it is delivered
  again, and no longer marks that check failed when it is rejected after
  repeated unfinished deliveries. A sender config the newer request had
  verified read as failed after such a rejection, until the check was run
  again. Messages queued before the upgrade are handled as before.
- A sender config no longer reads verified for a new sender address with
  the results of the old one. This could happen when the address was
  changed while a check request was being queued and the request then
  failed because its checks could not be queued.
