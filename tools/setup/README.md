# setup

The shell package behind `bin/setup`: every setup lane, the shared spine
they source, and the opt-in hook that sets up new worktrees.

| File | Role |
| --- | --- |
| `setup.sh` | The lanes: dev (default), `--test`, `--init`, `--reconcile`, `--doctor` (with `--bundle`), `--console`, `--help`. |
| `lib.sh` | Sourced by `setup.sh` and `new-worktree.sh`: output helpers, version gates, connectivity probes, dependency installs, `.envrc` generation, new-worktree helpers. Never executed. |
| `new-worktree.sh` | post-checkout hook (`.pre-commit-config.yaml`, id `new-worktree-setup`). Runs `bin/setup --dev` or `--test` in a worktree git just created, once a clone opts in. See [New worktrees (opt-in)](../../docs/development/README.md#new-worktrees-opt-in). |
| `guard-internal-push.sh` | Checks every outgoing ref for application changes when pushing to the internal audit repository. |
| `tests/*-test.sh` | Shell tests, run by `bin/testsuite run` (the `shell tests` job in `static-analysis.yml`). |

## Internal push guard

`bin/setup` and `bin/setup --test` install a copy in the clone's shared hooks
directory when run at the Git root. To install or update just this guard,
run the following from the root of each independent clone, using the
script from the application checkout.

```sh
/path/to/onetimesecret/tools/setup/guard-internal-push.sh --install
```

The guard runs as `pre-push` or as `pre-push.legacy` alongside pre-commit.
It leaves custom hook directories and unrelated hooks alone. For a custom
hook, forward both Git arguments and the complete ref list on stdin to
each check and stop the push if any check fails.

Fetch internal `main` or `develop` before pushing a new audit branch, or
one that was rebased. In a single-branch clone, name the tracking ref,
because `git fetch origin main` alone does not update it:

```sh
git fetch origin main:refs/remotes/origin/main
```

Allowed changes are under `docs/security/` and `.github/security-review/`,
plus `AGENTS.md` and `scripts/sync-internal-downstream.sh`. For a downstream
sync, fetch the matching application branch first. The guard checks for
a fast-forward or a clean merge of that exact tip into the same branch.
This local check applies only in clones with the hook installed. GitLab
API changes and pushes that skip hooks bypass it.

## Entry points

`bin/setup` is the public command (ADR-042). It finds the repository root
and runs `setup.sh` with the arguments unchanged. It holds no lane logic
and parses nothing.

The shim starts `setup.sh` with `"$BASH"`, the interpreter running the
shim, rather than through `setup.sh`'s own shebang. `installer.yml`'s macOS
job runs `/bin/bash bin/setup` to prove the lanes work under stock bash
3.2. Going through the shebang would run them under whichever bash comes
first on PATH instead. `tests/entry-point-test.sh` covers this.

`bin/install` (operator) and `bin/doctor` (support) are older public front
doors. Each keeps its own `--help` text and argument check, and runs
`bin/setup --init`, `--reconcile` or `--doctor`. ADR-042 would name them
after the domain. They are documented operator commands, so they keep
their names and stay thin.

`new-worktree.sh` calls `bin/setup`, the public command, not `setup.sh`.

## Constraints

- **Bash 3.2.** macOS ships 3.2, and the old install-dev.sh hard-failed
  there over one associative array (DX-15). No `declare -A`, `${var,,}`,
  `mapfile` or `readarray`. `installer.yml` parses every file here under
  `bash:3.2` and runs the dev and test lanes under `/bin/bash` on macOS.
- **The image ships the lanes.** The container images include `bin/`, so
  the `Dockerfile` copies `setup.sh` and `lib.sh`, and nothing else from
  this package, into the `final` stage, which every image starts from.
- **CI path filters.** A change here triggers `fresh-clone.yml`,
  `installer.yml` and `devcontainer-ci.yml` (`bin/setup`,
  `tools/setup/**`).
