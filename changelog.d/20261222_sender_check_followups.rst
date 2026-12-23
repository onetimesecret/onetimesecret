Fixed
-----

- A sender domain validation now tries a DNS lookup that no nameserver
  answered up to three times, waiting five seconds for each nameserver,
  and logs it as a timeout. It was read as a missing record after one
  attempt of over a minute, and a validation that uses the DNS cache kept
  that answer for ten minutes.
- A sender config that a check request has verified stays verified when a
  message left over from an earlier request is delivered again and then
  rejected after repeated unfinished deliveries. It read as failed until
  the check was run again. A leftover message delivered before both checks
  of the newer request have passed is handled as before, and so are
  messages queued before the upgrade.
- A sender config no longer reads verified for a new sender address with
  the results of the old one. This could happen when the address was
  changed while a check request was being queued and the request then
  failed because its checks could not be queued.
