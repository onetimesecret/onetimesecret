Security
--------

- A custom domain can no longer be registered under a spelling that DNS
  reads as one of the install's own hosts, or as a name under the base
  domain of ``site.host`` or ``features.domains.default``. The check on a
  new domain compared the name as typed. A name spelled with fullwidth
  letters or an invisible character passed it and was registered under
  the host's own name, so a lookup of that host found the domain, with
  its sign-in and SSO settings. The Unicode and A-label spellings of an
  internationalised host are compared the same way. Concerns installs
  with custom domains enabled (``DOMAINS_ENABLED``). A domain registered
  that way before the upgrade stays as it is. ``bin/ots domains doctor
  --all`` reports it as an ``ascii_index_conflict``, and the operator
  commands no longer adopt one that has no organization or enter it into
  the ASCII name index. (!5374)
