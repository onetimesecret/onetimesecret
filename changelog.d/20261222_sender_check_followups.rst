Fixed
-----

- A sender domain validation now tries a DNS lookup that no nameserver
  answered up to three times, waiting five seconds for each nameserver,
  and logs it as a timeout. It was read as a missing record after one
  attempt of over a minute, and a validation that uses the DNS cache kept
  that answer for ten minutes.
- A sender check message left over from an earlier check request no longer
  changes the state of a newer request's check before it has a result of
  its own. When such a message was delivered again and did not finish, the
  newer check read as in progress, or as failed once the message was
  rejected, until the check was run again. Messages queued before the
  upgrade carry no request mark and are handled as before.
