# tools/oci

The application image in CI, behind one command, `bin/oci` (ADR-042): build
it once per pipeline for testing, and run it in the container jobs. The
GitLab jobs in `.gitlab/ci/images.yml` call it, one `script:` entry each:

```console
$ bin/oci stage        # build the bake target main, push it to the project registry, write OCI_IMAGE_REF
$ bin/oci pull         # pull $OCI_IMAGE_REF (name@sha256:...)
$ bin/oci smoke        # container validation: the image boots next to Valkey and serves /
$ bin/oci lite         # build the lite image on top of it and test every combination of its settings
$ bin/oci e2e full     # container e2e: boot the image for a lane and run its Playwright suite
```

The design is in `docs/planning/2026-1110-gitlab-ci-migration-plan.md`: §4.6
"Image build" and §4.3 "Container jobs". Nothing here publishes an image.
Docker Hub and GHCR get theirs from
`.github/workflows/build-and-publish-oci-images.yml`.

`smoke` and `e2e` take an image name as their last argument and need only a
Docker daemon, so they also run on a workstation against an image built
there (port 3000 must be free):

```console
$ docker buildx bake -f docker/bake.hcl main --load \
    --set main.tags=onetime-test --set main.args.ALLOW_DEV_VERSION=true
$ bin/oci smoke onetime-test
$ bin/oci e2e simple onetime-test
```

`lite` takes a lite image followed by zero or more distinct lane names.
It runs all twelve by default and rejects duplicates before starting Docker.
Each run uses its own Docker network, containers and log directory. It
removes its temporary build tag on exit and leaves a supplied image alone.
It needs no port on the host.

```console
$ docker buildx bake -f docker/bake.hcl lite --load --set lite.tags=lite-test \
    --set main.args.ALLOW_DEV_VERSION=true
$ bin/oci lite lite-test
$ bin/oci lite lite-test full-jobs-external
```

## One build per pipeline

`bin/oci stage` builds the bake target `main` for `linux/amd64` with the
development version arguments of the GitHub test jobs and pushes it as
`$CI_REGISTRY_IMAGE/staging:pipeline-$CI_PIPELINE_ID`. `docker/bake.hcl`
keeps ownership of image names: the staging reference replaces the target's
tags on the command line (`--set main.tags=`). `OCI_PLATFORM` names another
single platform, for a run on a machine of another architecture; no pipeline
sets it.

It then asks the registry for the digest of that tag and writes one line to
`tmp/ci/oci-image.env`, which the build job declares as a dotenv report:

```text
OCI_IMAGE_REF=registry.gitlab.com/<group>/<project>/staging@sha256:<digest>
```

A job that tests the image `needs` the build job with its artifacts, runs
`bin/oci pull`, and uses `$OCI_IMAGE_REF`. `pull` refuses an empty value and
one that has no `sha256` digest. Pipelines overlap, and a tag can be moved;
the digest is the image this pipeline built.

In a GitLab job `stage` first removes group and other write access from the
checkout. GitLab fetches the sources with umask 0000 and `COPY` keeps modes,
so the image would otherwise carry world-writable files that an image built
from a GitHub checkout of the same commit does not.

## Registry cleanup

Every pipeline that builds leaves one tag, and nothing in this repository
removes it. Removing them is the work of the project's cleanup policy
(Settings, Packages and registries, Container registry), a project setting.
It has been on since Dec 23 2026 with the values below; while it is off, the
tags accumulate. The `pipeline-` prefix exists so that the policy's pattern
matches these tags and no other image the project keeps in its registry:

| Setting | Value |
|---|---|
| Remove tags matching | `pipeline-\d+` |
| Remove tags older than | 1 day |
| Keep the most recent | 1 tag per image name |
| Keep tags matching | empty |
| Run cleanup | every day |

A job that starts after its image is gone cannot run: a retry, or the manual
`container-e2e` job of a merge request, more than a day after the build.
Running the pipeline's build job again pushes the image again.

## The container jobs

They run the image next to a Valkey container on a Docker network inside the
job's daemon, where the application reaches Valkey as `redis`. They cannot
use `compose.test.yml`, which publishes Valkey on `127.0.0.1` only.
`OCI_VALKEY_IMAGE` in `lib.sh` is the Valkey they use, the same image as the
`valkey` service of `compose.test.yml`.

| Command | GitHub job | Passes when |
|---|---|---|
| `smoke` | `check-oci-image` in `ci.yml`, with the `test-docker-container` action | `/` answers 2xx within 30 attempts, 2 seconds apart, and again as an endpoint |
| `e2e <lane>` | `container-e2e-tests` in `e2e.yml` | the application answers within two minutes, `/` is 200 with the bootstrap state, the full lane has its authdb, Playwright passes the lane's suite, and no test passed only on a retry |
| `lite` | none | `tools/oci/tests/lite-startup.sh` passes, and so does every lane below |

`e2e` knows the three lanes of `e2e.yml`: `simple` (`e2e/all/`), `full`
(`e2e/full/`, full authentication mode) and `i18n` (`e2e/i18n/`, with
internationalization on). The settings each lane boots with, and the reason
for each, are in `e2e.sh`.

`lite` tests the image as people run it, in all twelve combinations of the
settings that change what runs in the container. A lane's name is its
combination, such as `full-jobs-external`:

| Part | Values |
|---|---|
| accounts | `off`; `simple`; `full`, the only mode with a SQLite authdb |
| jobs | `nojobs`; `jobs`, which is `JOBS_ENABLED=true` with RabbitMQ |
| datastore | `bundled`, the Valkey in the image; `external`, another Valkey through `REDIS_URL` |

Each lane checks the running app's authentication settings at `/bootstrap/me`,
creates and reads a secret, and checks the services in `docker/s6/README.md`.
It signs up and sends mail when accounts are enabled. Only full mode should
create `/app/data/auth.db` and store the account there.

With jobs enabled, a message must wait in RabbitMQ while the worker is
stopped and disappear when it restarts. This catches direct mail delivery
when the app cannot publish a job. With accounts off, the test uses a queue
ping instead of mail. The lane checks for unexpected service restarts before
stopping the container.

Secrets for the containers are generated per run, passed to `docker run` by
name and never printed. Each command collects logs before removing its
containers because the job's daemon is gone by `after_script`. Look in
`tmp/ci/container-validation/` for `smoke`, `tmp/ci/container-lite/run-*/`
for `lite` and `tmp/e2e-container-logs/` for `e2e`.

When `PLAYWRIGHT_JUNIT_OUTPUT_FILE` names a file, `e2e` also converts
Playwright's blob report to JUnit there with `playwright merge-reports`.
`e2e/playwright.config.ts` writes the blob report whenever `CI` is set, and
the variable is Playwright's own, so this needs no reporter for one CI host.

## Tests

`tools/oci/tests/oci-test.sh` runs under `bin/testsuite run`, offline, with
`docker`, `curl`, `openssl`, `pnpm` and `sleep` stand-ins on `PATH` and a
scratch directory as the checkout. The build, the push and the containers
themselves run only in a CI job. `tools/testsuite/gitlab-image-jobs-test.sh`
compares the commands and the jobs with the GitHub jobs they replace.
