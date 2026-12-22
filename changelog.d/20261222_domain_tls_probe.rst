Changed
-------

- The admin API call that sets a custom domain's validation strategy now
  requires the ``strategy`` parameter. A request without it, or with the
  name misspelled, was read as a request to clear the domain's own
  strategy. It is now answered with an error on the ``strategy`` field and
  nothing is written. A null or blank value still clears, which is what the
  admin console sends.
- ``bin/ots domains verify DOMAIN`` exits 1 when the check itself raised an
  error. It printed the error and exited 0. A check that ran and found the
  TXT record or the certificate missing still exits 0.

Fixed
-----

- ``bin/ots domains verify`` leaves out the TLS handshake for a Caddy
  on-demand domain whose first certificate issuance has a current failure.
  Such a run now looks the name up and stores whether it resolves. Before,
  the stored value stayed as an earlier run left it, so a domain first
  checked before its DNS record existed kept reading as not resolving after
  the record was added.
- The ``domain.verify`` audit event records ``tls_probe_skipped`` and
  ``vhost_check_skipped``, so a run that left out the TLS handshake or did
  not read the virtual host can be told from a full check.
- The admin console's Validation section showed the certificate step as
  done whenever a domain was ready, which says ownership is accepted and
  the name resolves. The step now follows the certificate result from the
  last stored edge status, and shows Unknown when none is on record.
- ``bin/ots domains verify`` no longer lists a domain it skipped (one with
  no organization) under ``ssl_failed`` because of a failure record left
  from an earlier issuance.
- ``bin/ots domains verify --all --json`` prints JSON when the filters
  match no domain. It printed a plain sentence.
- ``bin/ots domains verify`` says when a check did not read the virtual
  host because another change had the domain's name lock, and prints
  ``Persisted: yes (TXT result only)`` for such a run.
- The admin console's domain page asks the operator to type the domain
  name before a repair, transfer, removal or strategy change. It asked for
  the domain's public ID while the request sent the domain name from the
  loaded record.
