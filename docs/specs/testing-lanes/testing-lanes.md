# docs/specs/testing-lanes/testing-lanes.md

---

# Testing Lanes Design

## Purpose

Test lanes define the supported execution environments for Ruby tests. A lane
is one process boundary and normally one CI job or matrix row. The design
keeps local and CI test behavior aligned while protecting developer data and
isolating concurrent worktrees.

The caller-facing interface is documented in [`tests/lanes/README.md`](../../../tests/lanes/README.md).
This document records the design decisions and invariants that must remain true
when changing the lane runner, lane definitions, compose topology, or CI
integration.

## Architecture and ownership

`tests/lanes/` and the root `compose.test.yml` are the single source of truth
for what a lane needs. CI and local execution enter through
`tests/lanes/run`.

| Component | Responsibility |
| --- | --- |
| `compose.test.yml` | Test service images, ports, and published endpoints |
| `tests/lanes/base.env` | Environment shared by every lane |
| `tests/lanes/<lane>/env` | Lane-specific environment |
| `tests/lanes/<lane>/tasks` | The complete workload for a lane; its `env` declares code generation |
| `tests/lanes/overlays/` | Environment-only variations, such as billing |
| `tests/lanes/run` | Hermetic environment, service preflight, codegen, datastore isolation, and execution |
| `tests/lanes/run-all` | Local multi-lane composition, one-time codegen, prefixed logs, and result collection |
| `.envrc` files | Interactive lane environment; never the development environment |
| CI workflows | Gating, parallelism, artifacts, and reporting |

A lane directory represents a dimension that changes the test workload or
runtime topology, such as authentication mode or database engine. An overlay
represents an environment-only toggle. Do not create a lane for every overlay
combination: that duplicates the lane tree and obscures which dimension selects
specs.

## Lane taxonomy

| Lane | Services | Runs | CI job |
| --- | --- | --- | --- |
| `unit` | valkey, rabbitmq | `try:unit`, `spec:fast` | ruby-unit (T2) |
| `billing` | valkey, rabbitmq | `try:billing`, `spec:billing` | ruby-billing (T2) |
| `billing-integration` | valkey, rabbitmq | `try:integration:billing`, `spec:integration:billing` | ruby-billing-integration (T3, nightly only) |
| `browser` | valkey, rabbitmq | `rspec tests/browser` (Playwright: chromium, firefox, webkit) | ruby-auth-browser (T2) |
| `simple` | valkey, rabbitmq | `try:integration:simple`, `spec:integration:simple` | ruby-integration-simple (T3) |
| `full-sqlite` | valkey, rabbitmq | `spec:integration:full`, `spec:integration:oauth` | ruby-integration-full — SQLite row |
| `full-pg` | valkey, rabbitmq, postgres | `spec:integration:full:postgres` | ruby-integration-full — PG row |
| `full-pg-agnostic` | valkey, rabbitmq, postgres | `spec:integration:full:agnostic_on_pg` | ruby-integration-auth — PG agnostic row |
| `disabled` | valkey, rabbitmq | `spec:integration:disabled` | ruby-integration-disabled (T3) |
| `api` | valkey, rabbitmq | `spec:api` | blocking step, T3 simple job |
| `smoke` | valkey, rabbitmq | `pnpm test:smoke` | smoke-test (T3) |
| `migrations-sqlite` | valkey, rabbitmq | `spec:integration:migrations:sqlite` | migration-tests.yml — SQLite job |
| `migrations-pg` | valkey, rabbitmq, postgres | `spec:integration:migrations:postgres` plus dual-URL check | migration-tests.yml — PostgreSQL job |
| `selftest` | none | boundary fixture | none — driven by `spec/unit/lanes/` |

Every endpoint declared by a lane is preflighted, even when the resulting test
workload does not directly use that service. Therefore `api`, `browser` and
`smoke` still require RabbitMQ: `base.env` declares `RABBITMQ_URL` for all
lanes. `selftest` clears all service URLs and is the deliberate exception.

A lane may have a toolchain prerequisite the runner has no codegen token for.
`browser` needs the Playwright browser binaries (chromium, firefox, webkit),
which `bin/setup --test` and the CI job install; the lane's `tasks` preflights
them and exits 69 naming the install command: the harness itself refuses to
launch with a missing engine, but only after Ruby has booted and as a red
RSpec example rather than a tooling signal. On Linux the browsers' OS
packages (`playwright install-deps`, sudo/apt) are installed by CI and by the
contributor, never by `bin/setup` or a lane.

Billing is an overlay on full-mode lanes only. It requires
`AUTHENTICATION_MODE=full`; the runner rejects it elsewhere. Frontend Vitest,
lint, and type checking have no lane because they require neither lane services
nor lane environment.

## Safety invariants

The following invariants protect local developer state and make local results
comparable with CI:

1. Test endpoints are loopback-only and use the test-port scheme below; the
   runner-only RabbitMQ management endpoint is its documented exception.
2. Lane configuration contains no real secrets. Committed `base.env` values are
   public deterministic dummies; real configuration stays outside the repo.
3. A complete direct lane run executes the `LANES_CODEGEN` prerequisites
   declared by its lane environment. `run-all` executes their union once before
   starting children; do not move these prerequisites to CI-only setup.
4. Application test configuration originates in lane environment files, not the
   caller's shell.
5. CI policy is not lane policy. Lanes define the environment and workload;
   workflows decide whether a failure blocks, how work is parallelized, and how
   results are reported.

### Test service ports

Every test service is published only on `127.0.0.1`. Application test services
use `21xx` ports, while RabbitMQ's runner-only management API is published on
`12156`. Development services retain their canonical ports. This creates a
separate address space: leaked development configuration cannot reach test
services, and lane configuration cannot reach development datastores.

New application test services use `21` followed by the last two digits of their
canonical port. Valkey predates this convention and retains `2163`.

| Service | Test port | Canonical port |
| --- | --- | --- |
| valkey | 2163 | 6379 |
| postgres | 2154 | 5432 |
| rabbitmq (AMQP) | 2156 | 5672 |
| rabbitmq management API | 12156 | 15672 |

Port mappings belong only in `compose.test.yml`; lane environment files carry
matching `21xx` service URLs. The runner's hardcoded RabbitMQ management URL is
the sole `12156` exception; any other endpoint violates the isolation boundary.

## Per-worktree datastore isolation

Local worktrees share test service instances. They must not share fixtures.
Outside CI, the runner derives a deterministic index from the lane, normalized
overlay set, and repository root. This gives independently selected lanes in one
checkout distinct backing state as well as isolating sibling worktrees. The
index range is `1..65535`; Valkey is configured with 65536 databases (1024*64).

| Datastore | Shared mode | Isolated mode | Per worker |
| --- | --- | --- | --- |
| Valkey | database `0` | database index `1..65535` | one index per worker (below) |
| PostgreSQL | `onetime_auth_test` | `onetime_auth_test_w<index>` | one database per worker (below) |
| RabbitMQ | vhost `/` | vhost `w<index>` | shared by the lane's workers |

The index is exported as `LANES_DATASTORE_DB`. `spec/config.test.yaml` uses it
for `redis.uri`, and the runner aligns `REDIS_URL` and `VALKEY_URL`. This
selects a database on the existing test service; it must never alter the host
or port. The runner also rewrites the loopback RabbitMQ URL to `w<index>` and,
before the task starts, recreates that vhost and grants its URL user full
permissions through the management API on port 12156.

### Per-worker indexes

A lane may run its tasks over `n` workers (`LANES_WORKERS` in the lane `env`
file, overridden by `--workers <n>`; absent or `1` is serial). Workers are
isolated on the Valkey and PostgreSQL axes: worker `k` (1-based) uses index
`1 + ((index - 1 + (k - 1)) mod 65535)`, so worker 1 is the lane's own index
and the list wraps inside `1..65535`, never onto `0`; in shared mode (index
`0`) the workers use `0..n-1`. In a lane whose `AUTH_DATABASE_URL` is the test
PostgreSQL, each worker uses the database of its index (index `0` is the
unsuffixed one), and the runner provisions them before the tasks start. The
RabbitMQ vhost stays one per lane. The runner refuses more than one worker for
`smoke`. `--only` and `--console` run one process and use one worker.

The runner claims every worker index (owner marker and liveness token) and
reports the list through `--print-key` (`workers=<n> worker_dbs=<list>`).
`tests/lanes/support/worker-env <k|auto> <command>` derives one worker's
`LANES_DATASTORE_DB`, `REDIS_URL`/`VALKEY_URL`, auth database URLs, a per-worker
`LANES_RSPEC_STATUS_FILE` (`rspec-status.w<k>.txt`) and results path
(`--out <stem>_w<k>.json`) from the lane's, exports `LANES_WORKER`, and
executes the command; `auto` reads `TEST_ENV_NUMBER`, which `parallel_tests`
sets. The per-worker status files are merged back into the lane's after the
workers finish. Overlapping worker ranges of two lanes are detected by the
owner marker and the liveness token like any other collision, not prevented.

Only the lane's own index (worker 1) keeps its owner marker after the run.
The other workers' indexes are borrowed for the run: their markers carry a
60-second TTL that the runner renews, and are removed when the run ends. A
borrowed index's marker counts as a live owner only while the run that wrote
it holds that index's liveness token. Without this, a finished multi-worker
run would block every later lane whose own index it had borrowed, for as
long as the borrowing checkout exists.

### Shared mode and explicit assignment

Index `0` disables per-worktree isolation. CI uses it because each job owns its
services and the shared PostgreSQL database name is used by workflow steps.
Direct test commands outside the runner also use shared mode.

A lane `env` file or overlay may explicitly pin `LANES_DATASTORE_DB`. The
caller's shell may not: the hermetic boundary removes it. The runner verifies
that the Valkey service supports the selected index and reports the default
16-database configuration as a setup error.

### Valkey collision detection

The deterministic mapping can collide. A collision must fail rather than let
two worktrees contaminate each other's fixtures.

The runner stores an owner marker, `_lanes:owner`, containing the full
isolation key in the selected Valkey database. It claims a fresh marker
atomically with `SET NX`. A live owner from another checkout aborts the run and
requires an explicit index pin. If the recorded checkout no longer exists, the
runner may take over the stale marker and verifies the takeover. A marker with a
TTL is a borrowed worker index (see Workers): it is also stale once the run
that wrote it no longer holds that index's liveness token.

The same lane and overlay set cannot run twice in one checkout: they derive the
same key. A TTL-backed liveness token in Valkey database 0 detects that state
and rejects the second runner rather than letting both runs share fixtures.

There is intentionally no on-disk registry, reclamation process, or
cross-process file lock. The datastore is the shared coordination point. The
marker is removed by `pnpm clean:db` and is re-established by the next lane
run.

Inspect an owner with:

```console
$ valkey-cli -p 2163 -n <index> get _lanes:owner
```

### PostgreSQL provisioning and lifecycle

Per-worktree PostgreSQL isolation uses a database, not a schema. The existing
`onetime_migrator` role has `CREATEDB` and owns databases it creates, allowing
it to install `citext` and run `initialize_test_db.sql`, including
`DROP SCHEMA public CASCADE`, without a superuser.

Schemas would require per-schema grants, default privileges, and a
`search_path` on every connection, including Rodauth's. They would also test a
topology production does not use. Separate databases reuse the existing
cluster-scoped roles and exercise the migration and permission model directly.

`tests/lanes/support/provision_pg_database.rb` creates and initializes a
worktree database on its first PostgreSQL lane run. It holds a PostgreSQL
advisory lock across the operation so simultaneous runs cannot observe a
partially provisioned database. If initialization fails, it drops the database
instead of leaving an incomplete database that a later run could accept.

Worktree PostgreSQL databases persist after their worktrees are removed. To
identify stale databases, review this output before executing any generated
`DROP DATABASE` statements:

```console
$ psql -h 127.0.0.1 -p 2154 -U onetime_migrator -d postgres -tAc \
    "SELECT 'DROP DATABASE ' || quote_ident(datname) || ';' \
       FROM pg_database WHERE datname LIKE 'onetime_auth_test\\_w%'"
```

The shared `onetime_auth_test` database does not match this query.

## Hermetic execution boundary

The runner removes caller environment variables and exported shell functions,
then builds the test environment from `base.env`, the selected lane's `env`,
and requested overlays. This is an allowlist design: a denylist cannot safely
anticipate future connection settings, feature flags, or application settings
that might alter tests.

The exact retained caller variables are:

```text
PATH HOME CI LANES_NO_AUTOSTART RSPEC_OUTPUT_FILE COVERAGE
```

Each allowlisted name must remain justified as toolchain resolution or CI
plumbing. Application configuration belongs in `base.env` or a lane `env` file,
not this list.

### Runner ordering

The scrub is the runner's first substantive operation and must stay before
script-local assignments. Bash preserves an existing export attribute when a
script assigns the same variable name; a variable set before the scrub could be
removed as caller state and later be unbound. Keep new runner variables below
the scrub boundary.

The boundary also removes exported functions. Bash otherwise restores them in
an executed task process, permitting a caller profile, direnv setup, or shell
shim to shadow commands such as `git`, `bundle`, `docker`, `podman`, or `rake`.

### Bash compatibility

The scrub uses Bash 5 features, including `mapfile` and reliable empty-array
expansion under `set -u`. The required version is defined once in the root
`.bash-version`; `tests/lanes/run`, `bin/setup --doctor`, and the hermetic
boundary spec must read that file rather than duplicate the version.

The runner must reject older Bash before entering the boundary. `bin/setup`
remains Bash 3.2-compatible because it must run on macOS before a contributor
can install a newer Bash.

### Container clients

Container-client connection variables, including `DOCKER_HOST`,
`DOCKER_CONTEXT`, `DOCKER_CONFIG`, `CONTAINER_HOST`, and `XDG_RUNTIME_DIR`,
are deliberately excluded from the test environment. The runner preserves them
only long enough to invoke `docker compose` or `podman compose` for service
autostart. This supports non-default daemons such as Colima, OrbStack, and
rootless Podman without leaking container connection state into tests.

### Determinism and interactive shells

`NODE_ENV=test` and `TZ=UTC` are in `base.env`. They affect observable test
behavior and are intentionally also present in an interactive lane shell.
`LANG` and `LC_ALL` are set by the runner instead: locale is an execution
concern and must not silently alter every shell that enters a lane directory.

Lane `.envrc` files intentionally do not source upward past `tests/lanes/`.
An interactive lane shell therefore represents the lane environment rather than
the development environment. A gitignored `.overlays` file supplies optional
interactive overlays.

`LANES_DEBUG_ENV=1` is a diagnostic runner input. It reports every removed
variable and exported function; use that output to place required configuration
in lane files rather than extending the allowlist.

## Execution semantics

### Code generation

A lane declares generated prerequisites in `LANES_CODEGEN` in its `env` file.
A direct `tests/lanes/run <lane>` executes the declaration before its task. The
`--skip-codegen` flag is internal coordination for a caller that has already
completed that phase; it is not a general way to omit prerequisites.

`tests/lanes/run-all` reads the requested lane declarations, generates their
unique union under the runner-equivalent hermetic environment, and then starts
every child with `--skip-codegen`. This prevents concurrent writes to the
shared repository `generated/` tree. It emits per-lane logs and RSpec output in
`tmp/lanes/<timestamp>-<pid>/`; `--dry-run` reports the planned lanes,
prerequisites, ports, and paths without changing state.

`--parallel` is local-only. It requires services to be running before fan-out,
rejects `CI` (whose runners deliberately use shared datastore index 0), and
rejects a duplicate lane. The smoke lane cannot be included in a parallel run:
its task performs its own locale generation and is not safe to combine with
other lanes. Run it alone (normally `tests/lanes/run smoke`). Under
`--parallel` every child is started with `--workers 1`: the lanes are the
parallelism. A serial `run-all` leaves each lane its `LANES_WORKERS` default.
The `--dry-run` plan prints each child command as it will run.

### Targeted execution

`--only` is a fast path through the same hermetic environment and datastore
isolation, but it skips the lane's `tasks` file. It is therefore unsuitable as
the final validation of a change when that file owns generated prerequisites.

The runner dispatches `*_try.rb` files to `try --agent` and all other files to
RSpec. It accepts RSpec's `path:LINE` form. One invocation must contain only
one runner type.

## CI integration

Ruby test suites enter through lanes and `compose.test.yml`:

- `.github/workflows/ci.yml` uses the `run-test-lane` composite action for Ruby
  jobs. The composite selects the log capture profile
  (`--capture-logs --log-console off --quiet`), uploads CI-only RSpec result
  artifacts and the lane's log artifact, and writes job summaries; `ci.yml`
  supplies `COVERAGE` through `GITHUB_ENV`. Full-mode matrix
  rows are lane and overlay combinations. The `ruby-auth-browser` job runs the
  `browser` lane through the same composite, separately from the `unit` lane;
  CI never runs `--only` — a suite CI needs is a lane. The `browser`,
  `full-mfa`, `full-saml-platform`, `full-webauthn-verify` and
  `full-pg-agnostic` lanes run on a pull
  request only when auth is selected. The `billing` lane (`ruby-billing`)
  runs on every Ruby change, like `unit`. The `billing-integration` lane
  (`ruby-billing-integration`) and the billing overlay rows
  (`ruby-integration-billing`) run nightly only, never on a pull request
  (`docs/development/auth-ci.md`).
- `.github/workflows/migration-tests.yml` runs the `migrations-*` lanes through
  the same composite. Its concurrent-boot job is intentionally CI
  orchestration, not a lane, although it uses `compose.test.yml` services.
- `.github/workflows/ruby-4-preview.yml` runs lanes through the same composite
  so it gets the same log profile and log artifact. It is advisory, so it
  passes no results file and writes no RSpec results.
- `.github/workflows/fresh-clone.yml` invokes `unit` and then `browser`
  directly after `bin/setup --test`, validating the documented contributor
  path — including that `bin/setup --test` leaves the browser workload
  runnable. Only the browsers' OS packages are installed by the workflow.

Lane CI jobs run on Ubuntu 24.04, which satisfies the Bash 5 requirement.
The macOS installer workflow does not enter a lane.

Two constrained-environment exceptions are intentional:

- `ci.yml`'s container-validation job keeps its own `services:` block because
  it needs Valkey published beyond loopback for `host.docker.internal`.
- `devcontainer-ci.yml` and `installer.yml` run the fast suite directly. The
  devcontainer cannot nest containers, and macOS runners have no container
  runtime. These jobs validate installation paths, not the lane contract.
