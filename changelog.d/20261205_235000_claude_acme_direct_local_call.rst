.. A new scriv changelog fragment.

Security
--------

- The internal ACME permission endpoint (``/api/internal/acme/ask``) now
  answers only a direct call from the local Caddy process: the TCP peer must
  be loopback and the request must carry no forwarding header
  (``X-Forwarded-For``, ``X-Real-IP``, ``Forwarded``, ``X-Forwarded-Host``
  and the like). It previously judged the client address after forwarded
  headers were applied, so a request relayed by a reverse proxy on the same
  host counted as local. The loopback check reads the raw socket peer that
  otto's IP privacy middleware records, not the resolved client address.
  Caddy's on-demand TLS permission request sends no forwarding header and is
  unaffected.

Changed
-------

- ``etc/examples/Caddyfile-example`` blocks ``/api/internal/acme`` from
  public routing with a ``handle`` block, and the ACME README now lists the
  standalone ``apps/internal/acme/config.ru`` on loopback as the preferred
  deployment. Deployments that mount the endpoint in the main process should
  add the same block to their own Caddyfile.
