Added
-----

- The answer to a domain verification says whether the result was saved
  (``persisted``), and whether the certificate check was left out and until
  when (``tls_probe_skipped`` and ``tls_probe_retry_at``). The domain page
  and the admin console show both. (!5229)
- ``bin/ots domains remove`` says in the plan and in the result when the
  virtual host stays for another record of the same name (``vhost_kept``
  with ``--json``). (!5229)

Fixed
-----

- Verifying a custom domain no longer reports the domain as verified when
  the result could not be saved. The answer shows the domain as it is
  stored and asks for another check. (!5229)
- In the admin console, verifying a domain that has no organization now says
  that it was not checked. Before, the message said that the verification was
  complete. (!5229)
- With Caddy on-demand TLS, repeated clicks on Verify no longer start a new
  certificate order each time while the domain's first certificate fails.
  The certificate check is left out for 12 minutes after the last recorded
  failure. The DNS checks still run. (!5229)
- Removing a custom domain no longer deletes the virtual host that another
  record of the same name is served from. This includes the command that
  ``bin/ots domains doctor`` prints to finish a removal. (!5229)
- Repairing a custom domain while it is being removed no longer leaves an
  entry for the deleted domain in its organization's list. (!5229)
- A change to a custom domain is refused when the process has no datastore
  connection pool, for example in a ``bin/ots`` command that went on after
  its boot failed. Before, the change was saved without the check that the
  domain still exists. (!5229)
