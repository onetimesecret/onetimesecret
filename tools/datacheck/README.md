# datacheck

Read-only integrity checks of the Redis data Onetime Secret keeps. Operators
run them against production, so every check only reads: it walks keys with
SCAN and HSCAN and looks values up with HGET, EXISTS, ZRANGE, ZSCORE,
SMEMBERS and SISMEMBER. None of them boots the application; they need the
redis gem and nothing else.

## Running it

```bash
bin/datacheck --help
bin/datacheck display-domain-index --redis-url=redis://127.0.0.1:6379/0
bin/datacheck org-domain-membership --json
bin/datacheck orphan-domain-zset-leaks --max-examples=50
bin/datacheck phantom-receipts --redis-db=2 --json
```

| Command | What it compares | Categories | Was |
| --- | --- | --- | --- |
| `display-domain-index` | `custom_domain:display_domain_index` against each domain's `display_domain` | STALE, MISMATCH, MISSING | `scripts/validate_display_domain_index.rb` |
| `org-domain-membership` | each `organization:{id}:domains` set against each domain's `org_id` | PHANTOM, ORPHAN, STALE, MISSING | `scripts/validate_org_domain_membership.rb` |
| `orphan-domain-zset-leaks` | domains with no `org_id` against every organization's domain set | LEAKED | `scripts/validate_orphan_domain_zset_leaks.rb` |
| `phantom-receipts` | `custom_domain:{id}:receipts`, each receipt's `domain_id` and its `participations` set | PHANTOM, ORPHAN, STALE, MISSING, DRIFT_EXTRA, DRIFT_GONE | `scripts/detect_phantom_receipts.rb` |

`bin/datacheck <command> --help` describes each category. Every command takes
the same options, as the scripts did:

| Option | Meaning |
| --- | --- |
| `--redis-url=URL` | Redis or Valkey URL. Default: `VALKEY_URL`, then `REDIS_URL`. |
| `--redis-db=N` | Replace the database number in the URL. |
| `--max-examples=N` | Examples listed per category (default 20). Counts are always complete. |
| `--json` | JSON report instead of text. |
| `--help` | The command's help. |

Exit codes:

| Code | Meaning |
| --- | --- |
| 0 | No inconsistencies; or `--help`, or no command (the command list). |
| 1 | Inconsistencies found; or an unknown option, no Redis URL, or a Redis error. |
| 64 | An unknown command. |
| 69 | `bin/datacheck` found no `bundle` on `PATH`. |

The text and JSON reports, the options and the exit codes are the scripts'
own. Only the `Usage:` line of each command's help changed.

## Read only, by rule

No command in this package writes, deletes, expires or repairs anything, and
none may. Repairs belong to the application's own commands (`bin/ots domains
repair` and the others in
[`docs/development/data-migrations.md`](../../docs/development/data-migrations.md)),
which go through the models. `test/read_only_test.rb` runs every command
against a seeded server and fails if the server executed any command that is
not on its read-only allowlist or that `COMMAND INFO` flags as a write, if it
ran KEYS, if `rdb_changes_since_last_save` moved, or if any key's DUMP or
PTTL changed. A new Redis command in a check means a new allowlist entry in
that test, which review then sees.

## Runtime

`bin/datacheck` is the only supported entry point (ADR-042). It sets
`BUNDLE_GEMFILE` to this package's `Gemfile` and `BUNDLE_FROZEN=true`,
installs any gem the machine lacks from `Gemfile.lock`, and starts
`exe/datacheck` with `bundle exec`. `BUNDLE_FROZEN` is Bundler's equivalent
of `uv run --locked`: a `Gemfile` that has moved on from its lockfile is an
error, not a silent re-resolve. Install output goes to stderr, so `--json`
output stays parseable.

The bundle is `redis`, `json` and (for the tests) `minitest`, locked at the
versions the root `Gemfile.lock` resolves, which is what the scripts ran with
under `bundle exec`. The `Gemfile` names no Ruby version; the repository's
`.ruby-version` applies. After changing the `Gemfile`, or to follow a bump in
the root lockfile:

```bash
BUNDLE_GEMFILE=tools/datacheck/Gemfile bundle lock --update redis
```

## Layout

```text
tools/datacheck/
├── Gemfile, Gemfile.lock
├── exe/datacheck              started by bin/datacheck
├── lib/datacheck.rb
├── lib/datacheck/cli.rb       the only parser: command, then options
├── lib/datacheck/check.rb     the shared scaffolding: connection, reports, helpers
├── lib/datacheck/checks/      one class per command: declarations and detection phases
└── test/
```

A check subclasses `Datacheck::Check`, declares its help text, report title,
counters and categories as constants, and implements `#scan` with its
detection phases. The phases are the scripts' code, unchanged apart from
indentation.

## Tests

```bash
bin/testsuite datacheck            # the whole suite
bin/testsuite datacheck -n /json/  # minitest arguments pass through
```

`bin/testsuite datacheck` runs `test/run.sh`, which clears the caller's
environment the way `tests/lanes/run` does for the application suites
([AGENTS.md](../../AGENTS.md#running-tests)). It keeps `PATH`, `HOME`, `CI`,
`TMPDIR`, the variables that locate Ruby and its gems, and the proxy and CA
settings, pins the locale to `C.UTF-8`, then runs the suite under this
package's locked bundle. Do not run `test/run.rb`
directly.

The suite needs `redis-server` (or `valkey-server`) on `PATH`. It starts its
own server on a free port on 127.0.0.1, with no persistence, in a temporary
directory, and stops it at the end. It never reads a Redis URL from the
environment, and it unsets `VALKEY_URL` and `REDIS_URL` for every check it
starts, so a production URL in the shell cannot reach a test.

`test/support/fixtures.rb` seeds a dirty dataset with every category each
command reports, and a clean one that passes all four. The dirty dataset also
pins the places where the checks differ from each other on purpose, such as
which of them skip class-level keys like `custom_domain:owners:object`.

The GitLab `datacheck` job (`.gitlab/ci/lint.yml`) runs `bin/testsuite
datacheck` when this package, `bin/datacheck` or the job changes. The
`bundler-audit` job checks `tools/datacheck/Gemfile.lock` after the root
lockfile, on GitLab and in GitHub's `static-analysis.yml`.
