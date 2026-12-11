# GitHub workflows and GitLab pipelines compared

Measured on 2026-11-27. Evidence: every figure is read from a GitHub Actions
run or a GitLab pipeline named below; each is one run, not a median.
Companion to the [migration plan](2026-1110-gitlab-ci-migration-plan.md),
whose S6 block has the short form.

## 1. Result

- A merge request, a push and the weekly set run about the job time on
  GitLab that the same change ran on GitHub. Per job, GitLab is slower: the
  21 jobs that both run on a push to `develop` took 60 minutes on GitHub
  and 68 on GitLab.
- Three selections ran more on GitLab than on GitHub. Each is changed on the
  branch `ci/gitlab-path-parity`: Vitest in every pipeline, all ten install
  lanes on any pipeline-file change, and twelve nightly jobs that no GitHub
  schedule runs.
- The nightly stays above GitHub's after that: 140 minutes of job time
  against 94. The Ruby 4 preview is 42 minutes against 20, and the
  21 common jobs are 68 against 46. GitHub's nightly runs `main`; for
  `develop`'s code the same jobs take 60 minutes on GitHub.
- GitHub's minutes are free for this repository. GitLab's are metered, and
  the runner that matches GitHub's bills two compute minutes per minute. A
  full pipeline is 297 compute minutes.

## 2. Method

- **Job time** is the sum of the durations of the jobs that ran. It is not
  the time a pipeline takes on the clock.
- **Compute minutes** are GitLab's billing unit: job time times the runner's
  cost factor, 1 on `saas-linux-small-amd64` and 2 on
  `saas-linux-medium-amd64`.
- **GitLab job times** are from pipeline 3122702192 (merge request !5025 at
  77bc609945, every path-selected job, 59 jobs). The billing and preview
  lanes are from 3122596755, a manual run with `schedule=nightly` and the
  first run of the preview lanes.
- **GitLab job lists** are what `glci show` selects: for a merge request,
  with a commit that changes one file; for the other pipeline types, with
  the pipeline source and the `schedule` input set. "Rollup" is the
  configuration at 77bc609945. "This branch" is `ci/gitlab-path-parity`.
- **GitHub** figures are from the Actions API: every job with a result
  other than skipped, in every workflow run of one commit and one event.
  Job counts include the bookkeeping jobs (change detection, verdicts, the
  aggregate report, the metrics), which have no GitLab job. The Claude
  review workflows are left out.
- **Limits.** One run per figure. GitHub's scheduled workflows run on
  `main`; the GitLab times are for `develop`'s code. `glci` matches a
  trailing `/**` deeper than GitLab does, and no list here ends that way.

## 3. Which workflow became which job

"By path" means the job runs when the change touches one of its paths, or
a pipeline file. On a tag and in the nightly, path rules are always true.

| GitHub workflow | Runs on GitHub for | GitLab job | File | Merge request | Push | Tag | Nightly | Weekly |
|---|---|---|---|---|---|---|---|---|
| `ci.yml` | pull request, push to `main`, `develop` and tags, nightly, merge queue, dispatch | `hygiene` | `.gitlab/ci/lint.yml` | every | no | no | no | no |
|  |  | `frontend-build` | `.gitlab/ci/frontend.yml` | by path | every | yes | yes | no |
|  |  | `typescript-lint` | `.gitlab/ci/frontend.yml` | by path | by path | yes | yes | no |
|  |  | `i18n-validate` | `.gitlab/ci/frontend.yml` | by path | by path | yes | yes | no |
|  |  | `typescript-pilot` | `.gitlab-ci.yml` | by path | by path | yes | yes | no |
|  |  | `rubocop` | `.gitlab/ci/ruby.yml` | by path | by path | yes | yes | no |
|  |  | `host-proxy-wire` | `.gitlab/ci/ruby.yml` | by path | by path | yes | yes | no |
|  |  | `smoke-lane` | `.gitlab/ci/ruby.yml` | by path | by path | yes | yes | no |
|  |  | `ruby-lanes` | `.gitlab/ci/ruby.yml` | by path | by path | yes | yes | no |
|  |  | `ruby-lane-simple` | `.gitlab/ci/ruby.yml` | by path | by path | yes | yes | no |
|  |  | `ruby-auth-browser` | `.gitlab/ci/ruby.yml` | by path | by path | yes | yes | no |
|  |  | `ruby-auth-lanes` | `.gitlab/ci/ruby.yml` | by path | by path | yes | yes | no |
|  |  | `ruby-billing-lanes` | `.gitlab/ci/ruby.yml` | no | no | yes | yes | no |
|  |  | `image-build` | `.gitlab/ci/images.yml` | by path | by path | yes | yes | no |
|  |  | `container-validation` | `.gitlab/ci/images.yml` | by path | by path | yes | yes | no |
| `static-analysis.yml` | pull request, push to `main`, dispatch | `bundler-audit` | `.gitlab/ci/lint.yml` | every | every | yes | no | no |
|  |  | `shell-lint` | `.gitlab/ci/lint.yml` | every | every | yes | no | no |
|  |  | `shell-tests` | `.gitlab/ci/lint.yml` | every | every | yes | no | no |
|  |  | `logship` | `.gitlab/ci/lint.yml` | every | every | yes | no | no |
| `drift-guards.yml` | pull request, dispatch | `drift-guards` | `.gitlab/ci/lint.yml` | every | no | no | no | no |
| `docs-command-drift.yml` | pull request by path, dispatch | `drift-guards` | `.gitlab/ci/lint.yml` | every | no | no | no | no |
| `validate-config.yml` | dispatch | `config-validate` | `.gitlab/ci/lint.yml` | by path | by path | yes | no | no |
| `validate-register.yml` | pull request and push by path, weekly, dispatch | `validate-register` | `.gitlab/ci/frontend.yml` | by path | by path | yes | no | yes |
| `resolved-derive-gate.yml` | pull request and push by path, dispatch | `resolved-derive-gate` | `.gitlab/ci/frontend.yml` | by path | by path | yes | no | no |
| `bump-api-docs.yml` | pull request into `main` and push to `main` by path, dispatch | `api-docs-diff` | `.gitlab/ci/release.yml` | by path | no | no | no | no |
| `e2e.yml` | pull request, dispatch | `container-e2e` | `.gitlab/ci/images.yml` | by path | no | yes | no | no |
| `e2e-full-auth.yml` | pull request, push to `main`, `develop` and tags, nightly, merge queue, dispatch | `e2e-full-auth` | `.gitlab/ci/e2e.yml` | by path | every | yes | yes | no |
| `e2e-tenant-connect.yml` | pull request, push to `main`, `develop` and tags, nightly, merge queue, dispatch | `e2e-tenant-connect` | `.gitlab/ci/e2e.yml` | by path | every | yes | yes | no |
| `visual.yml` | pull request by path, dispatch | `visual` | `.gitlab/ci/e2e.yml` | by path | no | no | no | no |
| `migration-tests.yml` | pull request by path, nightly, dispatch | `ruby-migration-lanes` | `.gitlab/ci/ruby.yml` | by path | no | no | yes | no |
|  |  | `ruby-migration-concurrent-boot` | `.gitlab/ci/ruby.yml` | by path | no | no | yes | no |
| `ruby-4-preview.yml` | nightly, dispatch | `ruby-preview-rubocop` | `.gitlab/ci/ruby.yml` | no | no | no | yes | no |
|  |  | `ruby-preview-lanes` | `.gitlab/ci/ruby.yml` | no | no | no | yes | no |
| `compose-smoke.yml` | pull request by path, weekly, dispatch | `compose-smoke` | `.gitlab/ci/smoke.yml` | by path | no | no | no | yes |
|  |  | `full-stack-smoke` | `.gitlab/ci/smoke.yml` | by path | no | no | no | yes |
|  |  | `app-boot-pinned` | `.gitlab/ci/smoke.yml` | no | no | no | no | yes |
|  |  | `docker-run-readme` | `.gitlab/ci/smoke.yml` | no | no | no | no | yes |
|  |  | `compose-quick-start` | `.gitlab/ci/lint.yml` | by path | by path | yes | no | no |
| `baremetal-boot.yml` | pull request by path, weekly, dispatch | `baremetal-boot` | `.gitlab/ci/smoke.yml` | by path | no | no | no | yes |
| `secret-rotation.yml` | pull request by path, weekly, dispatch | `secret-rotation` | `.gitlab/ci/smoke.yml` | by path | no | no | no | yes |
| `fresh-clone.yml` | pull request by path, weekly, dispatch | `fresh-clone` | `.gitlab/ci/smoke.yml` | by path | no | no | no | yes |
| `installer.yml` | pull request by path, weekly, dispatch | `clean-room` | `.gitlab/ci/smoke.yml` | by path | no | no | no | yes |
|  |  | `bash-32-gate` | `.gitlab/ci/smoke.yml` | by path | no | no | no | yes |
| `devcontainer-ci.yml` | pull request by path, weekly, dispatch | `devcontainer` | `.gitlab/ci/smoke.yml` | by path | no | no | no | yes |

- `ci.yml`: No job for change detection, the verdict, the aggregate report or the metrics. `publish-oci` is removed: the image workflow has its own tag trigger.
- `drift-guards.yml`: The macOS job (`envref-macos`) stays on GitHub.
- `docs-command-drift.yml`: The last step of `drift-guards`.
- `bump-api-docs.yml`: The diff only. The deploy to Bump.sh stays on GitHub.
- `e2e.yml`: Uses the image `image-build` stages.
- `compose-smoke.yml`: `compose-quick-start` is the check that the first job of the workflow runs as a step. `compose-smoke` runs it too.
- `installer.yml`: The macOS job stays on GitHub.

Stays on GitHub: `build-and-publish-oci-images.yml` (a tag's publish waits
for GitLab's pipeline of that tag), `github-release.yml`,
`visual-archive.yml`, `mirror-issue-to-gitlab.yml`, the Bump.sh deploy in
`bump-api-docs.yml`, and the two macOS jobs.

## 4. A merge request, by what it changes

GitHub: one or two pull requests of that kind from October and November
2026. GitLab: the four scan jobs that the security policy adds to every
pipeline (14 minutes) are not counted.

| Change | GitHub jobs | GitHub job minutes | GitLab jobs, rollup | job minutes | compute minutes | GitLab jobs, this branch | job minutes | compute minutes |
|---|---|---|---|---|---|---|---|---|
| Documents only | 18 | 7 | 8 | 14 | 22 | 7 | 7 | 7 |
| Ruby, no auth path | 28 to 37 | 36 to 62 | 25 | 64 | 118 | 24 | 56 | 102 |
| Ruby, an auth path | 39 to 43 | 74 to 81 | 33 | 91 | 173 | 32 | 83 | 157 |
| `src/` | 37 to 40 | 71 to 75 | 29 | 72 | 130 | 29 | 72 | 130 |
| `Gemfile.lock` | 43 to 46 | 89 to 120 | 40 | 124 | 237 | 39 | 116 | 221 |
| `pnpm-lock.yaml` | 33 to 45 | 88 to 92 | 36 | 105 | 194 | 36 | 105 | 194 |
| A pipeline file other than `smoke.yml` | 43 to 45 | 91 to 96 | 55 | 153 | 284 | 45 | 109 | 199 |
| `smoke.yml` |  |  | 54 | 152 | 283 | 54 | 152 | 283 |
| A migration |  |  | 36 | 95 | 182 | 35 | 87 | 166 |
| `Dockerfile` |  |  | 15 | 38 | 67 | 14 | 31 | 51 |
| A spec file |  |  | 21 | 48 | 87 | 20 | 40 | 71 |
| `README.md` |  |  | 11 | 22 | 36 | 10 | 14 | 20 |
| A locale file |  |  | 14 | 32 | 55 | 13 | 24 | 39 |

- The two GitHub pull requests in the `src/` row also changed Ruby files.
- The GitHub pipeline-file row is two action updates, across 6 and 11
  workflow files.
- Documents only, rollup: 8 of the minutes are Vitest, which GitHub
  selects by the TypeScript paths.
- A pipeline file, rollup: 44 of the minutes are the ten install lanes.
  On GitHub a change to one workflow ran that workflow.

## 5. A push to `develop`, job by job

GitHub: the three push workflows at f0ce4af5de (runs 45966210190,
45966210107, 45966210131). The GitLab column is the most a push runs:
path-selected jobs run when the push touches their paths.

| GitHub job | seconds | GitLab job | seconds |
|---|---|---|---|
| T1 · TypeScript Lint | 84 | `typescript-lint` | 117 |
| T1 · i18n Validation | 31 | `i18n-validate` | 54 |
| T1 · Build Frontend Assets | 44 | `frontend-build` | 74 |
| T1 · Host Proxy Wire | 14 | `host-proxy-wire` | 62 |
| T1 · Ruby Lint | 88 | `rubocop` | 97 |
| T4 · Container Validation | 158 | `image-build` + `container-validation` | 275 |
| T2 · TypeScript Unit Tests | 439 | `typescript-pilot` | 476 |
| T2 · Ruby Unit Tests | 294 | `ruby-lanes: [unit]` + `ruby-lanes: [harness]` | 408 |
| T3 · Smoke Test | 212 | `smoke-lane` | 188 |
| T2 · Ruby Billing Tests | 178 | `ruby-lanes: [billing]` | 162 |
| T3 · Ruby Integration (API Contract) | 120 | `ruby-lanes: [api]` | 108 |
| T3 · Ruby Integration (Disabled Mode) | 176 | `ruby-lanes: [disabled]` | 160 |
| T3 · Ruby Integration (Simple Mode) | 238 | `ruby-lane-simple` | 261 |
| T3 · Ruby Integration (Full, PG, billing: off) | 122 | `ruby-lanes: [full-pg, postgres]` | 109 |
| T3 · Ruby Integration (Full, SQLite, billing: off) | 306 | `ruby-lanes: [full-sqlite]` | 267 |
| T3 · Ruby Integration (Strategies, isolated) | 147 | `ruby-lanes: [strategies]` | 127 |
| T2 · Ruby Auth Browser (SAML) | 181 | `ruby-auth-browser` | 225 |
| T3 · Ruby Auth Configuration (PG agnostic, billing: off) | 402 | `ruby-auth-lanes: [full-pg-agnostic, postgres]` | 591 |
| T3 · Ruby Auth Configuration (SQLite, MFA) | 119 | `ruby-auth-lanes: [full-mfa]` | 112 |
| T3 · Ruby Auth Configuration (SQLite, platform SAML) | 122 | `ruby-auth-lanes: [full-saml-platform]` | 106 |
| T3 · Ruby Auth Configuration (SQLite, passkey signup) | 110 | `ruby-auth-lanes: [full-webauthn-verify]` | 104 |
| signup → verify email → signin (real SMTP) | 281 | `e2e-full-auth: [full-auth, valkey mailpit rabbitmq]` | 232 |
| simple mode signup → verify email (real SMTP) | 151 | `e2e-full-auth: [simple-auth, valkey mailpit]` | 131 |
| custom host → /reauth → Connect callback (armed test process) | 165 | `e2e-tenant-connect` | 130 |
| Change detection, verdicts, aggregate, metrics (8 jobs) | 86 | none | 0 |
| none: `static-analysis.yml` runs on pull requests and pushes to `main` | 0 | `bundler-audit`, `logship: [3.11]`, `logship: [3.14]`, `shell-lint`, `shell-tests` | 260 |
| by path: the register gates; none for the other two | | `compose-quick-start`, `config-validate`, `resolved-derive-gate`, `validate-register`, each by path | 213 |
| **All 32 jobs** | **4268** (71 min) | **at most 35 jobs** | **5046** (84 min) |

GitLab's 84 minutes of job time are 154 compute minutes.

## 6. The nightly, job by job

GitHub: the five scheduled workflows on 2026-11-27 (runs 45938838574,
45940222320, 45941776771, 45939282215, 45940019405), on `main`. GitLab:
the nightly as it is on this branch.

| GitHub job | seconds | GitLab job | seconds |
|---|---|---|---|
| T1 · TypeScript Lint | 58 | `typescript-lint` | 117 |
| T1 · i18n Validation | 31 | `i18n-validate` | 54 |
| T1 · Build Frontend Assets | 36 | `frontend-build` | 74 |
| T1 · Host Proxy Wire | 19 | `host-proxy-wire` | 62 |
| T1 · Ruby Lint | 77 | `rubocop` | 97 |
| T4 · Container Validation | 208 | `image-build` + `container-validation` | 275 |
| T2 · TypeScript Unit Tests | 338 | `typescript-pilot` | 476 |
| T2 · Ruby Unit Tests | 242 | `ruby-lanes: [unit]` + `ruby-lanes: [harness]` | 408 |
| T3 · Smoke Test | 146 | `smoke-lane` | 188 |
| T2 · Ruby Billing Tests | 102 | `ruby-lanes: [billing]` | 162 |
| T3 · Ruby Integration (API Contract) | 61 | `ruby-lanes: [api]` | 108 |
| T3 · Ruby Integration (Disabled Mode) | 121 | `ruby-lanes: [disabled]` | 160 |
| T3 · Ruby Integration (Simple Mode) | 269 | `ruby-lane-simple` | 261 |
| T3 · Ruby Integration (Full, PG, billing: off) | 62 | `ruby-lanes: [full-pg, postgres]` | 109 |
| T3 · Ruby Integration (Full, SQLite, billing: off) | 178 | `ruby-lanes: [full-sqlite]` | 267 |
| T3 · Ruby Integration (Strategies, isolated) | 75 | `ruby-lanes: [strategies]` | 127 |
| T2 · Ruby Auth Browser (SAML) | 199 | `ruby-auth-browser` | 225 |
| T3 · Ruby Auth Configuration (PG agnostic, billing: off) | 363 | `ruby-auth-lanes: [full-pg-agnostic, postgres]` | 591 |
| T3 · Ruby Auth Configuration (SQLite, MFA) | 62 | `ruby-auth-lanes: [full-mfa]` | 112 |
| T3 · Ruby Auth Configuration (SQLite, platform SAML) | 57 | `ruby-auth-lanes: [full-saml-platform]` | 106 |
| T3 · Ruby Auth Configuration (SQLite, passkey signup) | 78 | `ruby-auth-lanes: [full-webauthn-verify]` | 104 |
| **The 21 jobs above** | **2782** | | **4080** |
| T3 · Ruby Billing Integration | 60 | `ruby-billing-lanes: [billing-integration]` | 104 |
| T3 · Ruby Billing Configuration (PG) | 62 | `ruby-billing-lanes: [full-pg, billing, postgres]` | 113 |
| T3 · Ruby Billing Configuration (PG agnostic) | 519 | `ruby-billing-lanes: [full-pg-agnostic, billing, postgres]` | 536 |
| T3 · Ruby Billing Configuration (SQLite) | 202 | `ruby-billing-lanes: [full-sqlite, billing]` | 274 |
| signup → verify email → signin (real SMTP) | 255 | `e2e-full-auth: [full-auth, valkey mailpit rabbitmq]` | 232 |
| simple mode signup → verify email (real SMTP) | 142 | `e2e-full-auth: [simple-auth, valkey mailpit]` | 131 |
| custom host → /reauth → Connect callback (armed test process) | 175 | `e2e-tenant-connect` | 130 |
| `migration-tests.yml` (4 jobs) | 161 | `ruby-migration-lanes`, `ruby-migration-concurrent-boot` (3 jobs) | 266 |
| `ruby-4-preview.yml` (11 jobs) | 1216 | `ruby-preview-rubocop`, `ruby-preview-lanes` (11 jobs) | 2544 |
| Change detection, verdicts, aggregate, metrics (8 jobs) | 92 | none: `rules` and the pipeline status | 0 |
| **All 51 jobs** | **5666** (94 min) | **44 jobs** | **8410** (140 min) |

GitLab's 140 minutes are 270 compute minutes a night.

Where the 46 minutes over GitHub come from:

| | GitHub | GitLab | Difference, minutes |
|---|---|---|---|
| The 21 common jobs | 46 | 68 | +22 |
| Ruby 4 preview | 20 | 42 | +22 |
| Billing lanes | 14 | 17 | +3 |
| Migration lanes | 3 | 4 | +2 |
| Auth e2e suites | 10 | 8 | -1 |
| Bookkeeping jobs | 2 | 0 | -2 |

- The common jobs: the same 21 jobs took 60 minutes in GitHub's push to
  `develop` (§5). So about 13 of the 22 minutes are the difference between
  `main` and `develop` on GitHub itself, and about 8 are GitLab. A lane
  job on GitLab installs its toolchain, starts a Docker daemon and pulls
  the test service images: about 50 seconds with a warm bundle cache and no
  toolchain image (plan, S1).
- The preview: 3122596755 was the first run of these jobs, so any cache
  they use was empty. Not measured again.

Twelve jobs were in the rollup's nightly and are not in this branch's. No
GitHub schedule runs them:

| Job | Runner | seconds | GitHub workflow | Its schedule on GitHub |
|---|---|---|---|---|
| `bundler-audit` | small | 37 | `static-analysis.yml` | none |
| `compose-quick-start` | small | 38 | `compose-smoke.yml` | weekly, as a step of its first job |
| `config-validate` | small | 86 | `validate-config.yml` | none |
| `container-e2e: [full]` | medium | 386 | `e2e.yml` | none |
| `container-e2e: [i18n]` | medium | 158 | `e2e.yml` | none |
| `container-e2e: [simple]` | medium | 192 | `e2e.yml` | none |
| `logship: [3.11]` | small | 48 | `static-analysis.yml` | none |
| `logship: [3.14]` | small | 35 | `static-analysis.yml` | none |
| `resolved-derive-gate` | small | 35 | `resolved-derive-gate.yml` | none |
| `shell-lint` | small | 66 | `static-analysis.yml` | none |
| `shell-tests` | small | 73 | `static-analysis.yml` | none |
| `validate-register` | small | 53 | `validate-register.yml` | weekly |
| **12 jobs** | | **1208** (20 min, 32 compute min) | | |

## 7. The weekly set, job by job

GitHub: the seven scheduled workflows on 2026-11-23. GitLab: the times of
the same jobs in 3122702192; the two published-image jobs run in the weekly
pipeline only and have no run yet.

| GitHub job | result | seconds | GitLab job | seconds |
|---|---|---|---|---|
| docker compose up (simple) | success | 37 | `compose-smoke` | 106 |
| docker compose up (full, source-built) | success | 283 | `full-stack-smoke` | 322 |
| docker compose up (app boot, pinned image) | success | 34 | `app-boot-pinned` | not run yet |
| docker run (README verbatim) | failure | 19 | `docker-run-readme` | not run yet |
| rake ots:secrets + build + puma boot under LANG=C | success | 115 | `baremetal-boot` | 150 |
| rotated SECRET is loud, non-destructive, recoverable | success | 91 | `secret-rotation` | 144 |
| bin/setup from zero | success | 892 | `fresh-clone` | 993 |
| bin/install from zero (baremetal) | success | 101 | `clean-room: [baremetal]` | 181 |
| bin/install from zero (posix) | success | 101 | `clean-room: [posix]` | 180 |
| bin/install from zero (ruby-old) | success | 19 | `clean-room: [ruby-old]` | 68 |
| bash 3.2 syntax gate (macOS parity) | success | 14 | `bash-32-gate` | 62 |
| bin/setup inside the devcontainer | failure | 300 | `devcontainer` | 428 |
| validate-register | success | 24 | `validate-register` | 53 |
| bin/setup on macOS (bash 3.2 + BSD userland) | failure | 401 | none: stays on GitHub | |
| **All 14 jobs** | | **2431** (41 min) | **13 jobs, 11 timed** | **2686** (45 min) |

## 8. Compute

- **One full pipeline** (3122702192): 59 jobs, 166 minutes of job time,
  297.21 compute minutes as GitLab bills it. 36 jobs on medium runners:
  131 minutes, 262 compute minutes. 23 jobs on small runners: 35
  minutes, of which the four scan jobs are 14.
- **By stage, job time:** test 62 minutes, smoke 44, e2e 24, lint 17,
  the scan jobs 14, build 5.
- **Volume:** 115 merge request pipelines and 57 push pipelines, 36 of
  them on `develop`, between 2026-11-13 and 2026-11-27.
- **Usage:** on 2026-11-27 the group had used 23,184 compute minutes in
  November: 10,309 in this project and 9,365 in the `macos` project.
- **Estimate, every job on hosted runners:** 35,000 to 50,000 compute
  minutes a month for this project at that volume. The nightly is about
  8,000 of them whatever is merged. The jobs on medium runners are
  88% of a full pipeline.

## 9. Not measured

- Medians, and a second run of anything.
- The preview and billing lanes with warm caches.
- `app-boot-pinned` and `docker-run-readme` on GitLab.
- The same jobs on small runners, with a toolchain image, or on a
  self-hosted runner.
- A tag pipeline (42 jobs) against GitHub's tag runs.
