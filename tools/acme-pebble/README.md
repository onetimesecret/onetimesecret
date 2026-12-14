# acme-pebble

Real certificate issuance through Caddy's on-demand TLS, against
[Pebble](https://github.com/letsencrypt/pebble), with the app's ACME
permission endpoint and certificate events in the loop. The RSpec suite in
`apps/internal/acme/spec/` stubs the middleware stack and posts events by
hand; this runs the processes the web hosts run.

```bash
bin/acme-pebble --caddy /path/to/ots-caddy
bin/acme-pebble --caddy-src ~/src/monorepo/debs/ots-caddy/src   # builds it with go
bin/acme-pebble --help
```

`run.sh`'s header is the reference: what it starts, the scenarios, the
ports, the evidence it keeps under `tmp/acme-pebble/`, and its exit status.
A run takes under two minutes. The CI job runs it twice: with the endpoint
mounted in the app, and with the standalone runner (`--standalone`).

It writes only to the Valkey it starts. A literal `redis.uri` in the
checkout's `etc/config.yaml` wins over the environment the command sets, so
in that case it refuses to start rather than write fixtures to your
datastore. Run it from a clean checkout instead:

```bash
git worktree add ../ots-acme-pebble HEAD
../ots-acme-pebble/bin/acme-pebble --caddy /path/to/ots-caddy
```

| File | What it is |
| --- | --- |
| `run.sh` | the command (`bin/acme-pebble`) |
| `fixtures.rb` | registers the domains through the app's write paths and reads back what the app recorded |
| `Caddyfile.in`, `pebble.json.in` | configs, rendered into `tmp/acme-pebble/` with the run's ports |
| `pebble.lock` | the Pebble release and the sha256 of each platform's archive |
| `ots-caddy.lock`, `fetch-ots-caddy.sh` | the ots-caddy build CI runs, from the monorepo's package registry |

## Why an ots-caddy build

Stock Caddy has no events handler that posts over HTTP. The
`events.handlers.ots_cert_report` module that does is part of the ots-caddy
package, built in onetime-internal/monorepo (`debs/ots-caddy`), which is
private. So the command takes a binary or a source checkout, and the CI job
downloads the build that ots-confexts pins (`web/scripts/ots-caddy.lock`
there; keep `ots-caddy.lock` here on the same version).

The CI job reads the monorepo's package registry with its job token. That
works once onetime-internal/monorepo lists onetimesecret/onetimesecret under
Settings > CI/CD > Job token permissions. Until then `fetch-ots-caddy.sh`
fails with HTTP 403 or 404 and says so.

## Failures it injects

Pebble does not check CAA and offers no rate-limit switch, so those two
reason categories are not covered here. The two it can produce:

- `rejected`: the name is in Pebble's `domainBlocklist`, so the order is
  refused with `urn:ietf:params:acme:error:rejectedIdentifier`.
- `validation`: pebble-challtestsrv answers the name with 127.0.0.2, where
  Caddy does not listen, so http-01 and tls-alpn-01 fail with
  `urn:ietf:params:acme:error:connection` or `unauthorized`.

A SERVFAIL from Pebble's DNS would not test the `dns` category: Pebble
reports a failed lookup as `malformed`, where Let's Encrypt says `dns`.

Caddy keeps the handshake of a failed order open while it retries (after
60s and 120s). The scenarios need only the first attempt's `cert_failed`,
so they close the handshake after 10 seconds. A later handshake for the same
name waits for Caddy's next retry, which is why `recovered` takes about a
minute.
