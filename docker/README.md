# Docker Deployment (Updated: 2026-07-10)

All Docker Compose configuration is maintained in this repository.
The separate [onetimesecret/docker-compose](https://github.com/onetimesecret/docker-compose)
repository is archived as of v0.24.

## Compose Files

| File                                        | Services                                              | Use Case                                                         |
| ------------------------------------------- | ----------------------------------------------------- | ---------------------------------------------------------------- |
| `docker-compose.yml`                        | Include wrapper                                       | Root entry point — defaults to simple                            |
| `docker/compose/docker-compose.simple.yml`  | App + Valkey                                          | Development, testing, minimal deployments                        |
| `docker/compose/docker-compose.full.yml`    | Caddy + App + Valkey + RabbitMQ + Workers + Scheduler | Full production                                                  |
| `docker/compose/docker-compose.mailpit.yml` | Mailpit (SMTP capture)                                | Email testing — include alongside simple                         |
| `compose.test.yml` (repo root)              | Valkey/Postgres/RabbitMQ on 21xx host ports           | Test lanes only (`tests/lanes/README.md`) — never for deployment |

Naming convention: deployment compose files are `docker-compose.*.yml` —
the stacks under `docker/compose/` plus the root `docker-compose.yml`
include wrapper. The root `compose.test.yml` is test-lane service
infrastructure with its own port scheme; it never runs the app.

## Switching Stacks

The stacks are separate files, selected one of two ways (they are not
Compose "profiles" — no `--profile` flag is involved):

1. Edit the `include` in the root `docker-compose.yml`:

   ```yaml
   include:
     # - path: docker/compose/docker-compose.simple.yml
     - path: docker/compose/docker-compose.full.yml
   ```

2. Or skip the wrapper and point Compose at a stack directly (this is
   what CI does):

   ```bash
   docker compose --env-file .env -f docker/compose/docker-compose.full.yml up
   ```

## Quick Start

Run this from the repository root to start the simple stack. It serves HTTP
on loopback only; use the full stack's TLS proxy for remote access. The setup
fills in missing keys in the default `.env`. If you select a stack with
`COMPOSE_FILE`, use `docker/compose/.env`, or override which environment
files Compose loads, supply both keys through that configuration. If `.env`
is a symlink, supply both keys in its target; the snippet leaves it untouched.

```bash
(
  set -e
  umask 077
  # Let .env supply any keys that are empty in the shell environment.
  [[ -n ${SECRET:-} ]] || unset SECRET
  [[ -n ${VALKEY_PASSWORD:-} ]] || unset VALKEY_PASSWORD

  # Ask Compose about keys and the stack selection without printing key values.
  configured=$(printf '%s\n' \
    'services:' \
    '  keys:' \
    '    image: "ots-keys:${COMPOSE_FILE:+custom-}${SECRET:+SECRET-}${VALKEY_PASSWORD:+VALKEY_PASSWORD-}check"' |
    docker compose -f - config --images)

  if [[ -L .env && ! -f .env ]]; then
    echo 'Refusing a broken .env symlink; supply a regular env file.' >&2
    exit 1
  fi

  # The included stack can load its own .env that this probe cannot see.
  if [[ $configured != ots-keys:custom-* && ! -e docker/compose/.env &&
        -z ${COMPOSE_ENV_FILES:-} ]] &&
    ! grep -Eiq '^(1|t|true)$' <<< "${COMPOSE_DISABLE_ENV_FILE:-}"; then
    [ -f .env ] || cp .env.example .env
    if [[ -L .env ]]; then
      for key in SECRET VALKEY_PASSWORD; do
        if [[ $configured != *"${key}-"* ]]; then
          echo "Refusing to add $key through an .env symlink; supply it in the linked file." >&2
          exit 1
        fi
      done
    else
      chmod 600 .env
    fi
    for key in SECRET VALKEY_PASSWORD; do
      if [[ $configured != *"${key}-"* ]]; then
        value=$(openssl rand -hex 32)
        printf '\n%s=%s\n' "$key" "$value" >> .env
      fi
    done
  elif [[ ! -e .env ]]; then
    # The app's Compose service still reads .env as an env_file.
    touch .env
    chmod 600 .env
  fi

  docker compose up
)
```

Then create an admin account (the app service is named `app` in both
stacks):

```bash
docker compose exec app bin/ots customers create me@example.com --role colonel
```

For the `docker exec` form of this command, see the
[Docker quick start](../README.md#quick-start-docker) in the root README.

## Environment Variables

| Variable                              | Stack        | Required                               | Default                           | Notes                                                                                             |
| ------------------------------------- | ------------ | -------------------------------------- | --------------------------------- | ------------------------------------------------------------------------------------------------- |
| `SECRET`                              | both         | yes (compose aborts if empty)          | —                                 | Root secret; HKDF input for derived keys. Back it up.                                             |
| `AUTHENTICATION_MODE`                 | both         | no                                     | `simple` / `full`                 | Set per stack by the compose files.                                                               |
| `AUTH_SECRET`                         | full         | yes for full auth (TOTP, login tokens) | —                                 | Independent secret; cannot be re-derived. Back it up.                                             |
| `ACCOUNT_ID_SECRET`                   | full         | yes in production (>= 32 bytes)        | —                                 | Obfuscates account IDs in email links and remember-me cookies.                                    |
| `ARGON2_SECRET`                       | full         | strongly recommended                   | —                                 | Password pepper; changing it invalidates all password hashes.                                     |
| `SESSION_SECRET`, `IDENTIFIER_SECRET` | both         | no                                     | derived from `SECRET`             | Only set to override HKDF derivation.                                                             |
| `FEDERATION_SECRET`                   | both         | multi-region only                      | —                                 | Must be identical across regions.                                                                 |
| `DOMAIN`, `CERTIFICATE_EMAIL`         | full (proxy) | yes for real TLS                       | `localhost` / `admin@example.com` | Let's Encrypt issuance via Caddy.                                                                 |
| `TRUSTED_PROXY_ENABLED`               | full         | no                                     | `true`                            | The app reads the client address from Caddy. See [Client addresses](#client-addresses).           |
| `CADDY_TRUSTED_PROXIES`               | full (proxy) | only behind another proxy              | `127.0.0.1/32 ::1/128`            | Ranges of a proxy in front of Caddy. See [Client addresses](#client-addresses).                   |
| `RABBITMQ_USER`, `RABBITMQ_PASS`      | full         | yes (full stack)                       | — (no default)                    | AMQP credentials; required — `docker compose up` fails fast if unset. Embedded in `RABBITMQ_URL`. |
| `JOBS_ENABLED`                        | full         | no                                     | `false`                           | See [Background Jobs](#background-jobs-jobs_enabled).                                             |
| `OTS_IMAGE_TAG`                       | both         | no                                     | pinned release                    | See [Image Version](#image-version-ots_image_tag).                                                |
| `RACK_ENV`                            | both         | no                                     | `production`                      |                                                                                                   |

## Client Addresses

In the full stack every request reaches the app through the bundled Caddy.
Caddy overwrites `X-Forwarded-For` with the address of the client, and the
compose file sets `TRUSTED_PROXY_ENABLED=true` so that the app uses it for rate
limits, bans, network restrictions and audit records. With `false` the app sees
Caddy's address for all visitors, and one visitor can use up a limit for
everyone. Compose prefers a value in your `.env`, so remove a
`TRUSTED_PROXY_ENABLED=false` line there.

- Do not publish port 3000 of the `app` service while this is on.
- If you mount your own Caddyfile, make sure that it overwrites
  `X-Forwarded-For` as `etc/examples/Caddyfile-example` does.
- If a load balancer, CDN or tunnel is in front of Caddy, set
  `CADDY_TRUSTED_PROXIES` to its address ranges, separated by spaces. Without it
  Caddy reports that proxy as the client, and it removes the country headers
  that a CDN adds. List every hop. The proxy has to send `X-Forwarded-For`.
  `private_ranges` stands for all private
  ranges; do not use it if clients can reach Caddy, or the proxy in front of it,
  from a private address.
- Visitors on private addresses (`10.0.0.0/8`, `172.16.0.0/12`,
  `192.168.0.0/16`, `169.254.0.0/16`, `fc00::/7`, `fe80::/10`) still share one
  address in the app. In its default mode the app takes a private address for a
  proxy, so it uses Caddy's address for all of them. The rate limits in Caddy do
  count these visitors one by one. Tailscale IPv4 addresses (`100.64.0.0/10`)
  are not in this group: the app sees them as they are.
- Docker can hide the address of an outside client from Caddy and show the
  gateway of its network instead: IPv6 clients of an IPv4-only network (the
  default here), Docker Desktop, rootless Docker. Those clients still share one
  address and its limits, and the app cannot tell them from visitors on private
  addresses. Enable IPv6 on `onetime-network` if you serve IPv6.
- In a network list such as `ADMIN_ALLOWED_CIDRS`, an entry that contains
  Caddy's Docker address admits all visitors of the two groups above, also those
  from the internet whom Docker shows as its gateway. Other entries for private
  ranges match nobody. An entry for `100.64.0.0/10` works.
  Do not leave the list empty: an empty list turns the network check off.
- `/health` answers 403 to a client on a private address that comes through
  Caddy. Health checks connect to the app directly.

The simple stack has no proxy and does not set this. If you put your own proxy
in front of it, see the `REVERSE PROXY / CLIENT IP` section of
[.env.reference](../.env.reference).

## Background Jobs (JOBS_ENABLED)

Off by default. With `JOBS_ENABLED` unset or `false`, the `worker-email`
and `scheduler` services sit idle and the web app sends email
synchronously in-process — the full stack works without touching this.

Set `JOBS_ENABLED=true` to have the web app publish jobs to RabbitMQ,
where `worker-email` consumes the `email` queue. The workers boot the
full application, so they read the same `.env`; `RABBITMQ_URL` is wired
by the compose file and the worker exits if RabbitMQ is unreachable
(compose restarts it). Scheduled jobs additionally require
`JOBS_SCHEDULER_ENABLED=true` for the `scheduler` service to have
anything to do.

## Image Version (OTS_IMAGE_TAG)

The compose files default `OTS_IMAGE_TAG` to a pinned release — the same
version the root README's `docker run` quick start uses — so a fresh
`docker compose up` is reproducible. Because releases before 1.0 can
introduce breaking changes between minor versions, we recommend pinning a
specific `vX.Y.Z` tag rather than a moving tag like `latest`. Override it
in `.env` or inline to run a different release:

```bash
OTS_IMAGE_TAG=vX.Y.Z docker compose up
```

At release time, bump the pinned tag in the root README and in the
`docker/compose/*.yml` defaults together.
`bin/lint version-pins` fails CI if they drift (see #3892).

## Data Persistence

- Valkey data (secrets, sessions) lives in the `onetime_maindb_data`
  named volume in both stacks.
- The full stack keeps `/app/data` (the sqlite `auth.db` for full
  authentication mode) in the `onetime_app_data` named volume, shared by
  the app, worker, and scheduler services. The simple stack has no
  `/app/data` mount — simple mode stores nothing there.

To keep `/app/data` in a host directory instead (e.g. for host-visible
backups), replace `app-data:/app/data` with `../../data:/app/data` on
the `app`, `worker-email`, and `scheduler` services. On Linux the
directory must be writable by the container user first:

```bash
mkdir -p data && sudo chown -R 1001:1001 data   # container runs as uid 1001
```

Migrating an existing bind-mount deployment to the named volume: copy
`auth.db` in after the first start, e.g.
`docker compose cp ./data/auth.db app:/app/data/auth.db`, then restart.

Note: the named volume self-initializes with correct (uid 1001)
ownership only on images that ship a `/app/data` directory. On older
published images, pre-create the ownership once:
`docker compose run --rm --user root app chown appuser:appuser /app/data`.

## Debugging Valkey

Neither stack publishes Valkey to the host: the `maindb` service uses
`expose` only, and `VALKEY_PASSWORD` is required. Debug from inside the
compose network, where `REDISCLI_AUTH` is already set:

```bash
docker compose exec maindb valkey-cli
```

## Building Images

For standalone builds (Docker Bake, Podman, CI pipelines), see [Build Architecture](../docs/architecture/build-architecture.md).

## Branding Overlay

Generated brand packs live under `public/branding/<name>/` (gitignored). Bake
one into the image with `--build-arg BRAND_PACK=<name>` — the `Dockerfile`
copies it over `public/web/` after the Vite build (look for `NOTICE: applied
brand pack overlay`) and fails the build if the pack was never generated. No
build arg = neutral defaults. The same pack can also be selected at runtime via
`BRAND_PACK` / `BRAND_ASSETS_DIR` (no rebuild).

Full asset list and other ways to override:
[branding-favicon](../docs/product/branding-favicon.md).
