Fixed
-----

- On the domain page of the admin console, the override form closes when the
  domain is read again, for example after a verification, and cannot be
  applied during that read. Before, an override of the resolving status
  applied next could also set the verified domain back to unverified. (!5234)
