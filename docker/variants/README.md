# Docker Variants

Alternative Docker builds for specific deployment scenarios.

## Lite Image

The Onetime Secret application and Valkey in one container, supervised by
s6-overlay. It runs as the non-root user `appuser` (uid 1001).

**Use case**: Quick testing, demos, development. With your own datastore, web
server, scheduler and worker in one supervised container.

### Build

```bash
docker buildx bake -f docker/bake.hcl lite
```

Run `bin/oci lite IMAGE` against a locally loaded lite image to test it in every
auth mode, with jobs off and on, on both datastores. GitLab CI runs the same
command ([tools/oci](../../tools/oci/README.md)).

### Run

```bash
docker run --rm -p 7143:3000 --name onetimesecret-lite ghcr.io/onetimesecret/onetimesecret-lite:latest
```

Access: http://localhost:7143

With the bundled Valkey the container is ephemeral by design: all data is lost
when it stops. This is a security feature. Valkey writes nothing to disk and
listens on the container's loopback interface only. Accounts are off unless you
set `AUTH_ENABLED=true`, and each start makes a new `SECRET` unless you set one.

> **Warning**: Not for production with the bundled Valkey. No data persistence.

### Run with your own datastore

Set `REDIS_URL` or `VALKEY_URL`, and `SECRET`. The bundled Valkey then stays off,
the scheduler starts, accounts are on as in the main image, and the data is
where your datastore keeps it:

```bash
docker run -p 3000:3000 \
  -e REDIS_URL=redis://redis:6379/0 \
  -e SECRET=your-secret \
  ghcr.io/onetimesecret/onetimesecret-lite:vX.Y.Z
```

A mounted `/app/etc/config.yaml` can set `redis.uri` and `site.secret` instead.
These settings override the environment defaults. With `AUTH_ENABLED=false`
the scheduler skips account expiry and continues to run other jobs.

Add `JOBS_ENABLED=true` and `RABBITMQ_URL` to run the job worker as well. See
the [lite image services](../s6/README.md) for what runs when, and for running
more than one container.

This replaces the `onetimesecret-s6` image, which is no longer built.

## Caddy Proxy Image

Custom Caddy build with rate limiting, security, and DNS plugins for automatic TLS.

**Use case**: Production reverse proxy with Let's Encrypt

### Build

```bash
# Default: Caddy 2.11.4 with Cloudflare DNS
docker build -f docker/variants/caddy.dockerfile -t onetime-caddy:v2.11.4 .

# With different DNS module (e.g., Route53)
CADDY_VERSION=v2.11.4; docker build -f docker/variants/caddy.dockerfile \
  --build-arg DNS_MODULE=route53 \
  --build-arg CADDY_VERSION=${CADDY_VERSION} \
  -t onetime-caddy:${CADDY_VERSION} .
```

### Run

```bash
docker network create onetime-network

docker run \
  --name onetime-proxy \
  --network onetime-network \
  -p 80:80 -p 443:443 \
  -v $PWD/etc/examples/Caddyfile-example:/etc/caddy/Caddyfile \
  -v onetime_caddy_data:/data \
  -e CERTIFICATE_EMAIL=admin@example.com \
  -e UPSTREAM_HOST=onetime-app \
  -e UPSTREAM_PORT=3000 \
  -e DOMAIN=secrets.example.com \
  --restart unless-stopped \
  --detach \
  onetime-caddy:v2.11.4
```

### Included Plugins

- `caddy-ratelimit` - Request rate limiting
- `caddy-security` - Security middleware
- `transform-encoder` - Log transformation
- `caddy-dns/*` - DNS challenge support (configurable)

See available DNS modules: https://github.com/orgs/caddy-dns/repositories

## See Also

- [Main Docker docs](../README.md) - Standard deployment
- [Lite image services](../s6/README.md) - What s6-overlay runs in the lite image
