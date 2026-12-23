Fixed
-----

- When two checks of a custom domain overlap, for example the scheduled
  refresh and a click on Verify, the one that looked the TXT record up last
  decides whether ownership is verified. Before, the check that saved last
  did: a domain could read as unverified after a newer check had found the
  record, or as verified after a newer check had not.
- A domain check no longer writes back an operator's verification override,
  or other settings of the domain, as they were when the check started.
