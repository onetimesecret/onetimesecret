Changed
-------

- The ``onetimesecret-lite`` image now bundles Valkey 8.1 in place of Redis
  8.0. ``REDIS_URL`` and ``VALKEY_URL`` work as before. Commands run inside
  the container use ``valkey-cli``: ``redis-cli`` is no longer in the image.
  (!5581)
