Changed
-------

- A verified sender address stays verified, and in use, while its domain
  is checked again. It read as pending from the moment the check was
  requested, and mail went out from the default sender until the check
  finished. The response to a check request can therefore say
  ``verified`` with both completion times empty: an API client that waits
  for the result should wait for ``dns_check_completed_at`` and
  ``provider_check_completed_at``, not for the status to change.
- The domain email settings say when the last check of a verified sender
  could not be completed. The API reports it as
  ``last_check_inconclusive``.

Fixed
-----

- A verified sender address no longer reads as failed after a check that
  got no answer, because a nameserver or the mail provider did not respond
  or the check did not finish. It is demoted when a DNS record is missing
  or wrong, or when the provider says that the domain is not verified. An
  address that was never verified is not verified by such a check.
- The Amazon SES status ``TEMPORARY_FAILURE``, for the identity or for its
  DKIM records, counts as a check without an answer. For the DKIM records
  it read as not verified, and a verified sender was put out of use. For
  the identity it was not read, and a new sender could be verified in
  spite of it.
- A sender domain check over the limit of checks per hour is no longer
  tried three times, marked as failed and sent to the dead letter queue.
  It ends without a result, and the domain email settings say when to try
  again.
- A nameserver that answers a sender DNS check with a server failure
  (SERVFAIL or REFUSED) is reported as a lookup without an answer. It was
  reported as a missing record, and that result was cached for ten
  minutes.
- A sender check no longer writes its result to a domain that was moved to
  another organization while the check ran, and neither does the rollback
  of a check request that could not be queued. A check that found the
  sender not verified is still recorded. The organization that has the
  domain now can check it again.
- An unexpected error in a sender check left over from an earlier request
  no longer marks the check of the newer request as failed when the sender
  is verified.
- A sender config no longer stays pending for good when the second of its
  two checks ends with an unexpected error.
- A sender domain at SendGrid no longer passes the provider check when
  SendGrid answers that it is not valid and lists no record results.
