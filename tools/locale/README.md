# locale

The locale tooling: compiling the flat-key content under `locales/content/`
into `generated/locales/`, the SQLite translation-task queue, the shared DB
tables, the validators, the translation-rules governance steps, and the
multi-locale batch scripts. The translator-facing workflow is documented in
[`locales/README.md`](../../locales/README.md) and the protocols next to it.

## Running it

```bash
bin/locale --help
bin/locale content compile --all          # what `pnpm run locales:sync` runs
bin/locale content hashes --apply
bin/locale tasks next de --stats
bin/locale validate hashes                # CI gate
bin/locale governance derive              # generated/i18n/ at the CI pin
bin/locale governance register-coverage --resolved generated/i18n/.resolved/de.json
bin/locale batch export-all --execute     # each batch script has its own --help
```

`bin/locale` is the supported entry point (ADR-042). It starts this package
through `uv run --locked`, so CI and a laptop run the same versions. If it
fails with "The lockfile at `uv.lock` needs to be updated", run
`uv lock --project tools/locale` and commit the result.

## Names

- The command and the domain are `locale`.
- The import package is `ots_locale`. A package named `locale` would shadow
  the standard library's `locale` module for anything that imports it.
- The console script is `ots-locale`. `uv run` puts the environment's `bin/`
  first on `PATH`, so a script named `locale` would shadow `locale(1)` for
  every program the tool starts.

## The `locales/scripts/i18n` wrapper

`python3 locales/scripts/i18n <args>` still works, with the same arguments,
output and exit codes. It runs this package on the `python3` that started it,
with nothing installed: the package has no runtime dependencies.

It stays because some callers cannot use `bin/locale` yet:

- **The build path.** `pnpm run locales:sync` (and so `prebuild`, `pnpm test`
  and `i18n:generate-types`) runs in the image build, in `bin/ci toolchain`
  jobs and in the test lanes. Those provide `python3` and no `uv`. Moving them
  to `bin/locale` makes `uv` a build prerequisite, which is a decision of its
  own (the image's base layer, the CI toolchain, `bin/setup`).
- **Branch worktrees.** `batch review-locale-branches validate` runs the CLI
  inside a worktree of each `i18n/update-<locale>` branch, so it uses the CLI
  that branch carries. Branches cut from a base without `tools/locale/` have
  only this path.

Everything else (contributor docs, translator protocols, slash commands, the
validation jobs) calls `bin/locale`.

## Command groups

| Group | What it covers |
| --- | --- |
| `content` | compile, decompile, hashes, add-field, remove-key, interpolate-product-name |
| `tasks` | create, next, update, export, audit |
| `db` | init, migrate, query, export, import, session |
| `validate` | pr, variables, glossary, hashes |
| `governance` | derive, register-coverage |
| `batch` | create-all, export-all, export-and-commit, branch-per-locale, pr-per-locale, review-locale-branches |

`argparse` is the only parser. The `governance`, `batch` and
`content interpolate-product-name` subcommands start a program that parses its
own arguments: everything after the subcommand name, `--help` included, goes
to it unchanged (`commands/passthrough.py`). Each was a file in
`locales/scripts/` with its own flags, help and exit codes, and keeps them.

## Layout

```text
tools/locale/
├── pyproject.toml           no runtime dependencies; extras: rich, test
├── uv.lock
├── src/ots_locale/
│   ├── cli.py               the parser; one register() per command group
│   ├── config.py            paths and the I18N_* overrides
│   ├── commands/            content, tasks, store (db), validate,
│   │                        governance, batch, passthrough
│   ├── register_coverage.py governance register-coverage
│   ├── interpolate_product_name.py
│   └── sh/                  the batch scripts and derive-governance.sh
└── tests/
```

The shell scripts are package files: run them through `bin/locale batch ...`
or `bin/locale governance derive`, not by path. Each finds the repository the
way it did in `locales/scripts/`:

- `export-all`, `export-and-commit` and `governance derive` use their own
  location, so they work from any directory.
- `create-all`, `pr-per-locale` and `review-locale-branches` use the Git
  checkout of the working directory.
- `branch-per-locale` reads `locales/content` relative to the working
  directory, so run it from the repository root.

The scripts that need the CLI call `bin/locale`. The one exception is
`review-locale-branches validate`, which runs each branch's own
`locales/scripts/i18n` (see the wrapper section above).

`rich` is optional. With it, `tasks next` prints a styled table; without it,
a plain aligned one. `bin/locale` does not install it, so its output matches
what a bare `python3` prints in CI and in the image build. Add it with
`uv run --locked --project tools/locale --extra rich ots-locale ...`.

## Tests

```bash
uv run --locked --project tools/locale python -m unittest discover -s tools/locale/tests
```

They run on the standard library. `pytest` is an optional extra
(`--extra test`). CI runs them in the i18n-validate jobs on GitHub and GitLab.
See [`tests/README.md`](tests/README.md) for how the CLI suite isolates itself
from the real content and database.

## `locales/pyproject.toml` is not this package

It configures pytest for `locales/tests/`, a separate suite over
`locales/db/schema.sql`. That suite predates the consolidated CLI: two of its
three files import modules that no longer exist, and no CI job runs it. It is
left where it is; whether to port or delete it is a separate change.

## Runtime version

`requires-python = ">=3.11"`. There is no `.python-version`, for the reason
`tools/envref/README.md` gives: CI pins the interpreter with
`actions/setup-python` or its image, and `uv.lock` pins what varies.
