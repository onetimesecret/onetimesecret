Changed
-------

- The Docker Compose stacks use Valkey 8.1.13 on Debian 13, instead of 8.1.3
  on Debian 12. It has the security fixes of Valkey 8.1.4 to 8.1.13. The
  data in the volume stays as it is. (!5590)

Fixed
-----

- ``bin/ots status`` and the startup banner show the version of the Valkey
  server. Before, they showed 7.2.4 for every Valkey version. (!5590)
