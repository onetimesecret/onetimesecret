Security
--------

- The status poll on a custom domain's verification page no longer counts
  as session activity. The page re-reads the domain every 10 seconds while
  setup is pending, and each read extended the inactivity deadline, so a
  session with that page left open did not reach its inactivity timeout.
  The poll now marks its requests with ``X-Session-Activity: passive``.

Changed
-------

- The verification page's status poll slows down while setup stays pending:
  every 10 seconds for the first two minutes, every 30 seconds until ten
  minutes, then once a minute. It returns to every 10 seconds when the tab
  becomes visible again and after a check from the Verify Domain button.

Fixed
-----

- The verification page shows the result of its first, automatic check
  inline with the written steps, as it does for a check from the Verify
  Domain button. Before, that result appeared only as a short notification,
  without the guidance on what to do next. The button waits until the first
  check is done, so two checks no longer run at once.
- The notice that the certificate is set up automatically and there is
  nothing more to do is removed when certificate issuance is reported as
  failed. It stayed beside the failure badge until the next check.
- A domain check that fails no longer leaves the previous check's result on
  screen beside the new error, and an earlier error no longer stays beside
  the result of a later check.
- The admin console's Domain Toolbox asks the operator to type the domain
  name before a repair or transfer. It asked for the domain's external ID
  while the request sent the domain name from the preview. The prompts in
  all 29 translated locales now also ask for the domain name.
- The admin console's domain detail page asks the operator to retype the
  domain name before applying a verification status override. Previously,
  the form sent the confirmation header without a typed confirmation.
