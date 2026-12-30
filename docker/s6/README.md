# Lite image services

The [lite image](../variants/README.md#lite-image) runs several processes in
one container under [s6-overlay](https://github.com/just-containers/s6-overlay).
This directory has its service definitions. `docker/variants/lite.dockerfile`
copies them to `/etc/s6-overlay/`.

```
docker/s6/
├── scripts/
│   ├── init         What the init service runs
│   └── datastore.rb Selects the datastore from the application configuration
└── services/
    ├── init/        Oneshot: picks the datastore, makes SECRET
    ├── valkey/      The bundled Valkey
    ├── web/         Puma, through bin/entrypoint.sh as in the main image
    ├── scheduler/   bin/ots scheduler
    ├── worker/      bin/ots worker
    └── user/        Bundle: everything the container starts
```

## What runs

| Service     | Bundled Valkey           | External datastore       |
| ----------- | ------------------------ | ------------------------ |
| `valkey`    | yes                      | off                      |
| `web`       | yes                      | yes                      |
| `scheduler` | off                      | yes                      |
| `worker`    | with `JOBS_ENABLED=true` | with `JOBS_ENABLED=true` |

The bundled Valkey runs only when the effective `redis.uri` is the image default,
`redis://localhost:6379/0`. The defaults read `VALKEY_URL` first, then `REDIS_URL`.
A mounted `/app/etc/config.yaml` can override that address. Any other address,
including `redis://127.0.0.1:6379/0`, selects an external datastore. Set a
stable `SECRET` or `site.secret` before starting with an external datastore.

A service that is off stays up as an idle `s6-pause` process and says so in the
log.

The worker needs RabbitMQ: set `RABBITMQ_URL`. Set `JOBS_ENABLED=true` in the
environment even when your `config.yaml` turns jobs on, because the service
reads only the environment.

Run **one container per datastore**. Nothing coordinates between schedulers, so
a second container would run every scheduled job again. Start further replicas
web only.

## Web server only

Replace the entrypoint. This leaves out s6, the bundled Valkey, the scheduler and
the worker, as in the main image:

```bash
docker run -p 3000:3000 \
  -e REDIS_URL=redis://redis:6379/0 \
  -e SECRET=your-secret \
  --entrypoint bin/entrypoint.sh \
  ghcr.io/onetimesecret/onetimesecret-lite:vX.Y.Z
```

Changing only the command leaves `/init` in place and still starts the services.

## Start, restart and stop

- **Start order.** `init`, then `valkey`, then the other three. They wait until
  the bundled Valkey answers `PING`. When `init` fails, or Valkey does not answer
  within 30 seconds, the container stops.
- **Crash.** s6 starts a service again when it exits. The bundled Valkey comes
  back empty.
- **Stop.** On SIGTERM, `web`, `scheduler` and `worker` stop first and Valkey
  last. The container exits with status 0. Puma gives open requests up to 30
  seconds (`etc/puma.rb`), and Docker kills the container after 10 unless you
  pass `docker stop --time`.

`/init` must be PID 1. Do not combine it with `docker run --init`, Compose's
`init: true` or a shared PID namespace.

## Inside a running container

`with-contenv` gives a command the settings that `init` made, such as `SECRET`:

```bash
docker exec <container> with-contenv bin/ots status
docker exec <container> s6-svstat /run/service/web
docker exec <container> s6-svc -r /run/service/worker   # restart
```

Every service logs to the container's output (`docker logs`).
