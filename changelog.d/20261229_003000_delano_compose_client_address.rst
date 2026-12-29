Security
--------

- The full Docker Compose stack now tells the app that the bundled Caddy is in
  front of it. Before, the app saw Caddy's address for every visitor, so each
  limit per IP address was one limit for the whole site and one visitor could
  use it up for everyone. ``TRUSTED_PROXY_ENABLED`` now defaults to ``true`` in
  that stack. A ``false`` in ``.env`` still wins, so remove that line. Visitors
  on private addresses do not change: the app still sees Caddy's
  address for all of them. (!5473)
- Network lists such as ``ADMIN_ALLOWED_CIDRS`` in the full Docker Compose stack
  are now compared with the visitor's own address, except for visitors on
  private addresses, who still appear as Caddy. Tailscale IPv4 addresses
  (``100.64.0.0/10``) are compared as they are: list that range if you use it.
  An entry for the Docker network admits every visitor on a private address, and
  also outside visitors whom Docker shows as its gateway (see
  ``docker/README.md``). Do you need the Admin area from a LAN or VPN with
  private addresses? Then keep that entry. Otherwise replace it with the ranges
  you do use. Do not leave the list empty: an empty list turns the network check
  off. (!5473)
- The rate limits in ``etc/examples/Caddyfile-example`` now count per client.
  Their key was not a placeholder that Caddy knows, so all clients shared one
  limit. If you copied that file, change ``key {remote_ip}`` to
  ``key {client_ip}``. (!5473)
- ``etc/examples/Caddyfile-example`` no longer lets a client on a private
  address choose its own IP address. Only loopback may name the client by
  default. If a load balancer, CDN or tunnel is in front of Caddy, set
  ``CADDY_TRUSTED_PROXIES`` to its address ranges; without that, Caddy reports
  that proxy as the client. The proxy has to send ``X-Forwarded-For``, because
  ``X-Real-IP`` is no longer read. Country headers are accepted from those proxies
  only, and request headers with an underscore in the name are dropped. (!5473)
- ``/health`` through ``etc/examples/Caddyfile-example`` answers 403 to clients on
  private addresses. Point a load balancer or monitor that used it at the app
  directly, or at ``/api/v2/status``. (!5473)
