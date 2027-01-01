Fixed
-----

- ``bin/ots domains inspect-vhost`` now finds the virtual host of an
  internationalized domain when the provider knows it only by its Unicode
  name. When the last check of the provider is more than five minutes old, the
  command asks for a new one. If none comes, it reports ``monitoring_stale``
  and not ``active_or_uncertain``, the result for a host with traffic.
  (!5552)
