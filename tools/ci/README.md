# tools/ci

The steps of a CI job that runs a test lane, behind one command, `bin/ci`
(ADR-042). The GitLab lane jobs (`.gitlab/ci/ruby.yml`) call them, one
`before_script:` or `script:` entry each:

```console
$ bin/ci toolchain              # apt packages, Docker Engine, Node, pnpm (interim)
$ bin/ci docker up              # a Docker daemon inside the job container
$ bin/ci services up valkey rabbitmq postgres
$ bin/ci prepare                # checkout modes, etc/ from etc/defaults, bundle and pnpm installs
$ bin/ci lane full-pg billing   # tests/lanes/run full-pg --overlay billing, CI log profile
```

Two jobs use part of it. `rubocop` needs only the gems, and
`frontend-build` (`.gitlab/ci/frontend.yml`) only the node modules:

```console
$ bin/ci prepare bundle         # one or more of: checkout, etc, bundle, pnpm
$ bin/ci rubocop                # the options of ci.yml's ruby-lint job
```

The browser suites (`.gitlab/ci/e2e.yml`) boot the application on the runner
and run Playwright against it. They use the same preparation, then one
command for the suite:

```console
$ bin/ci services up valkey mailpit rabbitmq   # mailpit adds compose.e2e.yml
$ bin/ci e2e full-auth          # or simple-auth, tenant-connect, visual
```

`bin/ci e2e` calls three smaller commands, which also run on their own:

```console
$ bin/ci secrets tmp/e2e.env    # six random test secrets, appended as NAME=value
$ bin/ci wait-http http://localhost:7143/ --contains __BOOTSTRAP_ME__ --attempts 60
$ bin/ci flaky-gate             # fails when a Playwright test passed only on a retry
```

The design is in `docs/planning/2026-1110-gitlab-ci-migration-plan.md`:
§4.3 for the execution environment, §5 for this package. The package has
only the commands a GitLab job calls today. The GitHub workflows still use
their composite actions.

## What runs where

| Command | Outside a GitLab CI job | In a GitLab CI job |
|---|---|---|
| `toolchain` | refuses | installs system packages as root |
| `docker up` | nothing to do when `docker info` answers; refuses to start a daemon | starts `dockerd` in the job container unless one answers |
| `services up <name>...` | `docker compose -f compose.test.yml up --wait -d <name>...`, with `-f compose.e2e.yml` as well when a name is defined there | the same, after `sysctl vm.overcommit_memory=1` |
| `prepare [<step>...]` | refuses | the named steps, or all four: removes group and other write access from the checkout root and the directories above it where the job's user owns them, seeds `etc/`, rewrites the checkout's `.bundle/config` and installs gems, installs node modules |
| `lane <lane> [<overlay>]` | runs the lane | runs the lane |
| `rubocop` | runs RuboCop through the bundle | the same |
| `secrets <env file>` | appends the secrets to the file | the same |
| `wait-http <url> [...]` | requests the URL until it answers | the same |
| `flaky-gate [<report>]` | reads the Playwright JSON report | the same |
| `e2e <profile>` | boots the application on port 7143 and runs the suite | the same |

The refusals key on `GITLAB_CI=true`. `toolchain`, `prepare` and the daemon
start mount filesystems, move cgroups, switch the iptables backend, install
packages, change directory modes or rewrite `.bundle/config`. Each of those
is harmless in a job container that is discarded afterwards, and harmful on
a workstation.

## The checkout's modes

GitLab's Docker executor fetches the sources with umask 0000, so the
checkout root and the directories above it are writable by every user.
`bin/setup --doctor --bundle` refuses to write its archive under such a
directory, and `spec/unit/setup/doctor_bundle_spec.rb` runs it in the unit
lane. `bin/ci prepare checkout` removes group and other write access from
each of those directories that the job's user owns; sticky ones are left as
they are.

## The daemon inside the job

`bin/ci docker up` follows what spike S1 ran on GitLab.com's hosted Linux
runners (plan §7, "S1, first pass"). The data root is under `CI_BUILDS_DIR`,
off the container's overlay root filesystem. The bridge MTU is copied from
the job's `eth0`. Docker Hub pulls go through `mirror.gcr.io`. The daemon
logs to `tmp/ci/dockerd.log`.

The job container is replaced before `after_script`, so the daemon and the
services are gone there. `bin/ci services up` and `bin/ci lane` write
`tmp/ci/services.log` themselves when they fail.

## The Ruby image's Bundler variables

The official Ruby image sets `GEM_HOME` and `BUNDLE_APP_CONFIG` to
`/usr/local/bundle`. `tests/lanes/run` clears both, so `bin/ci prepare`
installs into `vendor/bundle` and records that in the checkout's
`.bundle/config`. A `bundle` command typed straight into a job's `script:`
still has both variables and does not find those gems. `prepare`, `lane` and
`rubocop` unset them; a new command that calls `bundle` has to as well.

## The browser suites

`bin/ci e2e <profile>` is the steps of one GitHub job, in its order, with its
commands and pass conditions. `tools/ci/e2e.sh` lists the steps and what
differs from the workflows.

| Profile | GitHub job | Services |
|---|---|---|
| `full-auth` | `e2e-full-auth.yml`, row `full` | valkey, mailpit, rabbitmq |
| `simple-auth` | `e2e-full-auth.yml`, row `simple` | valkey, mailpit |
| `tenant-connect` | `e2e-tenant-connect.yml` | valkey |
| `visual` | `visual.yml` (`bin/visual`, then `bin/visual --archive`) | valkey |

- **One configuration.** The server, the worker, the seed script and
  Playwright read the settings of `tmp/e2e-<profile>.env`, which the command
  writes first and loads into itself. On GitHub `$GITHUB_ENV` does this. The
  file has the secrets in it and is outside `tmp/ci/`, so it is not an
  artifact. The log lists the settings and shows no secret or password.
- **What the job provides.** The services, gems and node modules, `etc/`,
  `generated/locales` and `generated/schemas`, the built frontend in
  `public/web/dist/`, and `jq`. The first three profiles also need
  Playwright's Chromium (`pnpm exec playwright install chromium --with-deps`).
  `visual` needs a container runtime: `bin/visual` runs Playwright in the
  image it names.
- **Logs.** The server and worker logs are
  `tmp/ci/e2e-<profile>-server.log` and `-worker.log`. After a failed step
  the command prints their tails, the Mailpit mailbox and the RabbitMQ
  queues where the profile uses them, and the state and logs of the test
  services. `after_script` cannot do that: the daemon is gone by then.
- **Verdict.** A failed step ends the run with that step's status. The flaky
  gate runs after every Playwright run, a failed one included, and a missing
  JSON report fails it.
- **Reporters.** The command passes no `--reporter`: that would replace the
  list in `e2e/playwright.config.ts`, and with it the JSON report the flaky
  gate reads. A job that wants a JUnit report sets `PW_TEST_REPORTER=junit`
  and `PLAYWRIGHT_JUNIT_OUTPUT_FILE`, which Playwright reads itself.
- **`/dev/shm`.** A job has 64M. Playwright starts Chromium with
  `--disable-dev-shm-usage`, so the browser does not use it, and no command
  here remounts it. The env step prints its size.

Outside a GitLab job these four commands run as they do in one. `bin/ci e2e`
listens on port 7143 and writes to database 0 of the test Valkey.

## The toolchain command

`bin/ci toolchain` is a stand-in for the toolchain image (plan §4.3). A job
on that image does not call it, and the command goes away with the last job
that does.

## Tests

The suites in `tools/ci/tests/` run under `bin/testsuite run`, offline.
`ci-test.sh` covers dispatch, the refusals outside a GitLab job, and the
commands that can run against stand-in `docker` and lane-runner executables.
The daemon start and the installs run only in a GitLab job, which is where
they are tested.

`e2e-test.sh` runs each profile in a scratch directory against stand-ins for
`bin/ots`, `bin/visual`, `pnpm`, `bundle`, `curl` and `docker`. It compares
the env file of each profile with what the workflow's provisioning step
writes when that step is run in the suite, and the Playwright command with
the workflow's. `secrets-test.sh`, `wait-http-test.sh`, `flaky-gate-test.sh`
and `services-test.sh` cover the commands of those names. A real boot of the
application, and `bin/visual`, run only in a job.
