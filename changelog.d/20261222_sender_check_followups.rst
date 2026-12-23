Fixed
-----

- A sender domain validation now tries a DNS lookup that no nameserver
  answered up to three times, waiting five seconds for each nameserver,
  and logs it as a timeout. It was read as a missing record after one
  attempt of over a minute, and a validation that uses the DNS cache kept
  that answer for ten minutes.
