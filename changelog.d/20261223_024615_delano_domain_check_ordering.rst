Fixed
-----

- When two checks of a custom domain overlap, for example the scheduled
  refresh and a click on Verify, the one that looked the TXT record up last
  decides whether ownership is verified. Before, the check that saved last
  did: a domain could read as unverified after a newer check had found the
  record, or as verified after a newer check had not. No step is needed on
  upgrade: a domain gets a lookup time with its next check, and until then
  the check that saves last still decides. (!5235)
- A domain check stores what it found and nothing else. It no longer writes
  back an operator's verification override, or other settings of the domain,
  as they were when the check started. An override that an operator sets or
  removes while a check runs now stays set or removed, unless the check
  finds the TXT record, which verifies the domain as before. (!5235)
- A domain check that got no answer about the TXT record no longer replaces
  a result that another check stored while it ran. When such a check starts
  the seven days after which a domain without an answer loses its
  verification, an older check that is saved later no longer ends them.
  (!5235)
- A domain check that lost its lock before it saved no longer verifies a
  domain: it reports an error, and the next check decides. When it did not
  find the TXT record, it still withdraws the verification. In both cases
  the virtual host it read is not stored. That the domain does not resolve
  is stored, unless a check that read the status later found that it does.
  (!5235)
- In the admin console, an override of a domain's verified or resolving flag
  writes only the flags it names. It no longer puts back the result, status
  and virtual host of a check that finished while the override was saved.
  (!5235)
- ``bin/ots domains doctor --repair`` no longer stops with an error, after
  removing a valid entry from an organization's list, when a domain moves to
  that organization during the run. (!5235)
