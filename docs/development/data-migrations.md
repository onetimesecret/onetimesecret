# Data migrations and record updates

This guide helps contributors choose a mechanism for changing stored data
and helps operators identify how to run it. Onetime Secret keeps model data
in Valkey/Redis through Familia and, in full authentication mode, account
data in PostgreSQL or SQLite through Sequel.

Use the table to choose a tool, then read its section before running it.
Tracking means recording which migrations have been applied; it does not
mean that a tool automatically backs up data.

| Need | Tool | Tracked? | Where |
|------|------|----------|-------|
| One-shot, versioned transform of Redis data tied to a release | [Familia migration + `bin/ots migrate`](#familia-migrations-binots-migrate) | Yes, on every `--run` | `migrations/` |
| Backfill or dedupe that needs app services (Stripe, billing ops) | `bin/ots migrations <name>` command | No | `lib/onetime/cli/migrations/` |
| Short-lived nightly convergence of drifted field values | Housekeeping chore + `bin/ots housekeeping` | No | `lib/onetime/models/*/chores/` |
| Ongoing detection and repair of index/collection drift | Scheduled maintenance jobs, `domains doctor`, `customers doctor` | No | `lib/onetime/jobs/scheduled/maintenance/` |
| Auth database schema | Sequel migration, run at boot | Yes, `schema_info` | `apps/web/auth/migrations/` |

Read-path tolerance is another option: let readers accept both old and new
formats before updating stored records. The `boolean_encoding` feature on
the CustomDomain config models and `HomepageConfig#secrets_mode_value`
coercion are examples. Remove tolerance only after verifying that no records
or active writers still require the old format.

## Before running commands

Run commands from the repository root in a configured application environment,
with the project's Ruby dependencies installed. The CLI boots the application;
check that its database configuration targets the intended environment.
Stripe backfills also require billing configuration and Stripe credentials,
and can make API reads even in dry-run mode.

Review the release-specific instructions and take a recoverable backup before
changing data. Dry-run behavior differs by tool: Familia migrations and
operational backfills default to dry-run and need `--run` to write, but
housekeeping runs write immediately. Auth migrations can run during
application boot. A migration dry-run is not a guarantee that boot itself
is read-only.

## Familia migrations (`bin/ots migrate`)

Familia ships a Redis-native migration framework under
`Familia::Migration`. The original `BaseMigration`, `ModelMigration` and
`PipelineMigration` classes in this repo were upstreamed to it in Familia
2.1; `lib/onetime/migration.rb` is now a one-line `require`.

Three base classes share the forward lifecycle: `prepare`,
`migration_needed?`, then `migrate`. An optional `down` method implements
rollback separately.

- `Familia::Migration::Base` for key-level work with raw `redis` access.
  Subclasses set `migration_id`, `description`, and `dependencies`.
- `Familia::Migration::Model` defaults to scanning `{prefix}:*:object`; a
  subclass can replace `@scan_pattern`. Its `prepare` method must set
  `@model_class`. By default, it hands each loaded Familia model object
  (`Horreum`) to `process_record(obj, key)`. It provides per-record error
  isolation and progress logging. Set `@interactive = true` to open Pry on
  errors. Override `load_from_key` when a different object is needed, such
  as a `Familia::SortedSet` for an orphan key.
- `Familia::Migration::Pipeline` batches SCAN results and issues HMSETs
  through a Redis pipeline. Subclasses implement `should_process?` and
  `build_update_fields`, or override `execute_update` for anything other
  than HMSET. Use smaller batches (50 to 200) than for `Model`.

For forward migrations invoked through the CLI, wrap every write in
`for_realsies_this_time? { }`; the block is skipped without `--run`. Count
work with `track_stat(:name)`; counters print in the summary. Model migrations
can use `validate_before_transform?` and `validate_after_transform?` hooks
for JSON Schema validation through `Familia::SchemaRegistry`. Validation
failures are counted and logged, not automatically rejected. Pipeline
migrations bypass these per-record hooks; their dry runs scan records but
do not execute the transformation callbacks.

Applied state lives in Redis under the `familia:migrations` prefix (the
Familia default; this app does not override it):

| Key | Type | Content |
|-----|------|---------|
| `familia:migrations:applied` | sorted set | migration_id scored by timestamp |
| `familia:migrations:metadata` | hash | migration_id to JSON (duration, keys scanned/modified, reversible) |
| `familia:migrations:schema` | hash | model name to SHA256 of field names and types, for drift detection |
| `familia:migrations:backup:{id}` | hash, configurable TTL (24h by default) | field-level rollback data, when explicitly backed up |

Schema digests and field backups are framework facilities, not automatic
Runner output. Each field backup refreshes the backup hash's expiry.

`Familia::Migration::Runner` orders pending migrations by a topological
sort of `dependencies`. The CLI drives it through
`Onetime::CLI::MigrateRunner`, which owns the outcome policy for every
modifying path (batch, single migration, rollback) under one invariant:

> A modifying run is dependency-checked, runs the full lifecycle
> (`prepare`, `migration_needed?`, `migrate`, or `prepare`, `down`), and is
> recorded in the registry exactly once, only after it succeeds.

Outcomes and their effect on the registry:

| Outcome | Meaning | Recorded? | Exit |
|---------|---------|-----------|------|
| `success` | `migrate` completed with no record errors | Yes, on `--run` | 0 |
| `skipped` | `migration_needed?` returned false | No | 0 |
| `partial` | isolated record errors (`track_stat(:errors)` or a Model/Pipeline `error_count`) | No; re-run after investigating | 1 |
| `failed` | `migrate` raised, or returned `false` (a refused apply) | No | 1 |
| `already_applied` | single `--run` of a migration the registry already lists | No change | 1 |

A batch stops at the first outcome other than `success` or `skipped`. A
batch dry run records nothing, so it treats the migrations it has already
previewed successfully as satisfied dependencies for the rest of the batch.
If `record_applied` itself fails after `migrate` wrote data, the row is
`failed` and nothing is recorded; a re-run whose `migration_needed?` is now
false is `skipped`, which is also never recorded.
`Familia::Migration::Runner#run` called directly defaults to a real run;
`MigrateRunner` defaults every entry point to dry-run and the CLI passes
`--run` explicitly.
`Familia::Migration::Script` registers Lua scripts for atomic field
rename/copy/delete, TTL-preserving key rename, and backup-then-modify.

### Layout and the CLI wrapper

Migrations live in dated folders, one folder per release-day batch:

```
migrations/
  2026-04-17/20260417_01_backfill_homepage_config.rb
  2026-06-06/20260606_01_unique_index_json_to_raw.rb
  2026-07-03/20260703_01_disable_homepage_auth_links.rb
  2026-07-03/20260703_02_backfill_homepage_secrets_mode.rb
  2026-07-27/20260727_01_backfill_signin_config.rb
  2026-10-15/20261015_01_rename_ascii_display_domain_index.rb
```

`bin/ots migrate` defaults to the newest dated folder, not every migration
in the repository. Use `--dir` to select an older batch; loading the parent
`migrations/` directory does not recursively load its dated subdirectories.

Inspect a batch, then preview it or one migration:

```bash
bin/ots migrate --dir migrations/2026-07-27                 # status
bin/ots migrate --dir migrations/2026-07-27 --validate      # dependency check
bin/ots migrate --dir migrations/2026-07-27 --dry-run       # preview all pending
bin/ots migrate migrations/2026-07-27/20260727_01_backfill_signin_config.rb
```

Without `--run`, every action is a dry run: the migration runs its
lifecycle with guarded writes disabled and nothing is recorded. Inspect each
migration's summary before applying it.

Apply the batch, or one migration, with `--run`, then check status:

```bash
bin/ots migrate --dir migrations/2026-07-27 --run
bin/ots migrate migrations/2026-07-27/20260727_01_backfill_signin_config.rb --run
bin/ots migrate --dir migrations/2026-07-27
```

Single-migration and batch execution follow the same path: dependencies must
be recorded as applied, and a successful `--run` is recorded once. A
migration the registry already lists is refused for a modifying single run;
roll it back first if it must run again. A bare ID matches exactly or by a
unique partial match; an ambiguous match is refused. A full file path loads
only that file, avoiding class-name collisions between batches, and selects
its migration regardless of the basename.

Rollback is not a general recovery procedure. None of the current migrations
defines `down`. `--rollback MIGRATION_ID` requires an applied, reversible
migration with no applied dependents among the loaded classes. It is a dry
run without `--run`. With `--run` it instantiates the migration in actual-run
mode, calls `prepare` then `down`, and removes applied state only when
`down` completes without raising or counting record errors.

Familia's `familia:migrate` rake tasks are not loaded in this repo; use
`bin/ots migrate`. The command dispatch is implemented in
[`migrate_command.rb`](../../lib/onetime/cli/migrate_command.rb).

Write tests as tryouts under `try/migrations/` (see
[`unique_index_json_to_raw_try.rb`](../../try/migrations/unique_index_json_to_raw_try.rb)
for the pattern: seed legacy data, run
dry, assert nothing changed, run for real, assert the new shape and that
the migration is a no-op on re-run).

### Deploy readers and data changes separately

Deploy schema changes and logic changes separately. A migration that runs
against a model whose loader already assumes the new shape can fail to
load the very rows it needs to fix. The `Model` class header carries the
same warning.

## Operational backfills (`bin/ots migrations <name>`)

A separate family of hand-written commands for work that needs application
services rather than a Redis scan, or that is expected to be re-run as a
reconcile. They are not Familia migrations, are not tracked in the
registry, and are all dry-run by default with `--run` to execute.

```bash
bin/ots migrations backfill-email-hash            # Organization email_hash for federation
bin/ots migrations backfill-stripe-email-hash     # same hash into Stripe customer metadata
bin/ots migrations backfill-subscription-status   # subscription fields from Stripe
bin/ots migrations backfill-secret-counts         # per-customer secrets_active recount
bin/ots migrations backfill-capabilities          # compare legacy and v0.27 authorization data
bin/ots migrations grant-probono-entitlements     # legacy identity-plan customers
bin/ots migrations dedupe-instances               # JSON-quoted duplicates in class sorted sets
bin/ots migrations dedupe-participations          # same, per-instance participation sets
bin/ots migrations dedupe-relationships           # same, per-instance relationship sorted sets
```

The convention is a thin CLI adapter over an operation or job class that
owns the logic, so the scheduled job and the manual command are one
implementation. `backfill-secret-counts` over `SecretCountReconcileJob` is
the reference example. Follow it for new commands.

### Roll out verified-mailbox federation

1. Record the UTC start time **before the first region deploys**. Deploy the
   new readers in all regions before changing Stripe metadata.
2. Preview `bin/ots migrations backfill-email-hash` in every region, then
   run it with `--run`. Do the same for `backfill-stripe-email-hash` in
   every region that owns Stripe customers. Resolve reported errors before
   recording the UTC completion time.

   `backfill-email-hash --run` moves a workspace with a federated plan to
   the free plan, sets its subscription status to `canceled` and clears
   its federated status when its stored hash differs from the new one,
   which every hash an earlier release wrote does, or when it has no sole
   active owner with mailbox proof. The preview counts these workspaces
   under `Updated`, together with plain hash updates; `--verbose` lists
   each one as `Would reconcile`. Nothing in this procedure restores them.
3. In Stripe Events, list **all** `customer.subscription.deleted` events
   between those timestamps (inclusive), including successful deliveries.
   Save their subscription IDs before Stripe's event retention expires.
   An acknowledged deletion may have found neither a workspace nor a hash.
4. For each ID, confirm no other customer for the same verified mailbox
   has a continuing subscription; resolve ambiguous identities manually.
   In **each receiving region**, using the originating Stripe account, run:

   ```sh
   bin/ots migrations backfill-stripe-email-hash --reconcile-deleted sub_ID
   bin/ots migrations backfill-stripe-email-hash --reconcile-deleted sub_ID --run
   ```

   Review the workspace and pending-record counts before applying. A region
   with zero matching workspaces can still have a pending grant to retire.
   Investigate unexpected zeroes, missing proof, or API errors using the
   verified account identity. The command checks current subscriptions and
   skips customers with a non-terminal replacement. Verify that the affected
   workspaces now have free-tier entitlements.

### Roll out the v0.27 authorization fields

1. On a copy of the target data, run `bin/ots migrations backfill-capabilities`.
   The command compares each organization's feature list and its active members'
   four pre-v0.27 capabilities with the older inputs. Investigate reported
   differences. Use `--org PUBLIC_ID` to retry one organization.
2. Run the comparison on the deployment, then add `--run` to populate the
   new fields. Repeating it reconciles fields after an interruption. Current
   servers also refresh the fields when reading permissions. Both versions
   continue to read legacy member feature overrides.
3. Remove older servers and workers from rotation before using typed overrides.
   The existing Colonel override routes accept `kind=feature` for an organization
   and `kind=capability` for a membership. Grant and revoke receive the name in
   `entitlement`. A clear with a kind removes overrides of that kind. Omit
   `kind` to use the existing mixed override operation. A typed feature grant or
   revoke applies even in standalone mode and unmaterialized plan fallback.
   Historical organization overrides in those modes keep their previous effect.
   An older worker can clear a typed override's legacy copy and later add it
   again without recording either change in the typed fields. Drain those workers
   before the first typed edit.
4. Before starting an older binary, suspend override edits and run
   `bin/ots migrations backfill-capabilities --check-rollback` on current data.
   A nonzero exit reports an organization where the older reader would answer
   differently or an override for a capability introduced in v0.27. Keep v0.27
   serving until the operator reconciles the discrepancy and the check passes.
   Clearing overrides changes access and requires the normal operator decision.
   Legacy entitlement sets remain available to the previous release.

The three `dedupe-*` commands exist because Familia v2 JSON-encodes scalar
values, so the JSON-encoded member `"abc"` (including the quote characters)
and the raw member `abc` can coexist. Redis treats them as distinct members. `lib/onetime/cli/migrations/deduplication_helper.rb` holds the
shared detection.

## Housekeeping chores (`bin/ots housekeeping`)

Familia's `feature :housekeeping` adds a `chore :name do |obj| ... end`
DSL. A chore is a short-lived convergence routine: register it, run it
nightly until the data is clean, then delete it along with any read-path
tolerance it was covering for. It is not a migration and is not tracked.

```ruby
# lib/onetime/models/organization/chores/standardize_planid.rb
Onetime::Organization.chore :standardize_planid do |org|
  # return truthy when the record was modified
end
```

Chores registered today:

| Model | Chore | Converges |
|-------|-------|-----------|
| Customer | `reserialize_fields` | bare-string field values from pre-Familia-v2 records |
| CustomDomain | `migrate_incoming_secrets_to_config` | legacy `incoming_secrets` JSON blob into IncomingConfig records |
| CustomDomain | `normalize_boolean_encoding` | boolean fields on the config models to their declared storage encoding |
| Organization | `standardize_planid` | legacy planid values to the current catalog |
| Organization | `standardize_owner_id` | `created_by` backfilled from `owner_id` |
| Organization | `ensure_member_through_models` | missing OrganizationMembership rows for pre-v0.25.6 members |
| Organization | `materialize_standalone_entitlements` | entitlement snapshots for orgs created before create! materialized them |

**`housekeeping run` writes immediately; it has no dry-run option.** Use
`list` to inspect available chores. `--limit` limits records scanned, not
records modified.

```bash
bin/ots housekeeping list                                      # models with chores
bin/ots housekeeping run Onetime::Organization                 # every chore, every instance
bin/ots housekeeping run Onetime::Organization standardize_planid
bin/ots housekeeping run Onetime::Organization --limit 50
```

`HousekeepingJob` runs the same thing on a schedule. Configure under
`jobs.maintenance.housekeeping` (`enabled`, `cron`, `batch_size`, and an
optional `models` allowlist). Chore bodies own persistence and must be
idempotent; the job owns iteration, error isolation, and stats.

Each chore file header states its branches and the condition for removing
it. Keep that up to date; the header is the removal checklist.

## Audit and repair

Use framework methods for model-level checks, scheduled jobs for recurring
maintenance, and doctor commands for targeted investigation.

**Familia's audit/repair methods** are available on every Horreum class:
`audit_instances`, `audit_unique_indexes`, `audit_multi_indexes`,
`audit_participations`, `audit_related_fields`, `audit_cross_references`,
and a combined `health_check` returning an `AuditReport`. Related-field and
cross-reference checks require `audit_collections: true` and
`check_cross_refs: true`, respectively. Repair methods include
`repair_indexes!` for unique indexes and `repair_all!(verify: true)` for
repair followed by verification; cross-reference drift has no automatic
repair counterpart.

`rebuild_instances` uses a temporary key and atomic swap, without a fenced
lock. Do not assume every generated `rebuild_<index>` behaves the same way:
class-level multi-index rebuilds delete live buckets before repopulating them. `Familia.stale_indexes` detects pre-2.10 JSON-encoded unique
index values at boot; `20260606_01_unique_index_json_to_raw` is the
migration that used it.

**Scheduled maintenance jobs** under `lib/onetime/jobs/scheduled/maintenance/`
predate the Familia layer and implement their own scans against the seven
models in `MaintenanceJob::INSTANCE_MODELS`. The phantom, participation,
index, and instance repair jobs default to `auto_repair: false`; review their
JSON audit reports before enabling repair. The data audit is read-only.
Secret-count reconciliation and entitlement materialization write when
scheduled and have no `auto_repair` gate.

| Job | Config key | Default cadence |
|-----|------------|-----------------|
| `PhantomCleanupJob` | `jobs.maintenance.phantom_cleanup` | every 1h |
| `ParticipationGcJob` | `jobs.maintenance.participation_gc` | daily 05:00 |
| `IndexRebuildJob` | `jobs.maintenance.index_rebuild` | daily 04:00 |
| `InstancesRebuildJob` | `jobs.maintenance.instances_rebuild` | weekly, Sun 03:00 |
| `DataConsistencyAuditJob` | `jobs.maintenance.data_audit` | every 6h, read-only |
| `SecretCountReconcileJob` | `jobs.maintenance.enabled` (master toggle; no separate enable switch) | daily 04:30 |
| `EntitlementMaterializeJob` | `jobs.maintenance.entitlement_materialize` | daily 03:00 |

`InstancesRebuildJob` merges rather than swaps and aborts if the diff
exceeds 20% of the set. When adding a new consistency check, prefer
Familia's audit methods so the check tracks the model's declared
relationships automatically; `domains doctor --familia-audit` shows how to
append them to a bespoke report.

### Inspect and repair specific records

Replace `DOMAIN` with the target domain. Start with reports:

```bash
bin/ots domains doctor DOMAIN --familia-audit
bin/ots customers doctor --all
bin/ots customers role reconcile
```

The following commands make changes:

```bash
bin/ots domains repair DOMAIN --apply
bin/ots customers doctor --all --repair
bin/ots customers role reconcile --apply
```

`domains repair` can adopt an orphaned domain; use `--org-id` with the intended
organization ID when needed. `customers role reconcile` compares the role
multi-index with each customer's role field.

`customers role reconcile` exists because Familia's partial writes
(`save_fields`, `multi_field_update`, `commit_fields`) maintain multi
indexes add-only: a value change SADDs into the new bucket and leaves the
old membership in place. Only a full `save` through the app's override
removes it.

Standalone read-only validators live in `tools/datacheck/`, behind
`bin/datacheck`. They need only the Redis URL, not the application:

```bash
bin/datacheck display-domain-index --redis-url=URL
bin/datacheck org-domain-membership --redis-url=URL
bin/datacheck orphan-domain-zset-leaks --redis-url=URL
bin/datacheck phantom-receipts --redis-url=URL --json
```

Each exits 1 when it finds inconsistencies. See
[`tools/datacheck/README.md`](../../tools/datacheck/README.md) for the
categories and options.

## Record-level primitives

For one-off fixes in a console, prefer the narrowest write:

| Method | Writes | Notes |
|--------|--------|-------|
| `obj.save` | every persistent field | clears dirty tracking; Customer's override removes stale role memberships |
| `obj.save_fields(:a, :b)` | named fields | class-level multi-index maintenance is add-only; unique indexes track old values |
| `obj.multi_field_update(a: 1, b: 2)` | named fields, serialized | same index behavior as `save_fields` |
| `obj.apply_fields(**h)` | in-memory only | follow with `save` |
| `obj.atomic_write { ... }` | scalars + collection ops | one MULTI/EXEC; `watch_keys:` for optimistic locking |
| `Model.build(...) { ... }` | create-only, atomic | raises `RecordExistsError` on collision |
| `obj.refresh!` | reloads from Redis | discards unsaved changes |
| `obj.re_encrypt_fields!` then `save` | encrypted fields | key rotation |
| `Model.storage_inspect(id)` | nothing | decodes raw HGETALL for debugging |

`obj.dirty?` and `obj.changed_fields` show tracked in-memory changes, not
the full set of fields that `save` writes. Class-level multi-index updates
can remain add-only even on a full save unless an application override
removes stale memberships.

Depending on configuration, Familia warns or raises when a collection is
mutated on a parent with unsaved scalar changes. This guard can be disabled
and is suppressed inside `atomic_write`.

## Legacy tolerance already in the models

Three kinds of read-path tolerance exist and each has a stated end
condition. Do not extend them without one.

- **Familia deserialization** accepts legacy plain-string values and
  legacy JSON-quoted identifiers, logging `Legacy plain string in ...` or
  a rebuild warning instead of failing. The `reserialize_fields` chore and
  the index rebuild migration are the converging steps.
- **`deprecated_fields` features** on Customer, Receipt and Secret keep
  old field declarations (`custid`, `viewed`, `received`, Stripe ids on
  Customer) so legacy hashes still load. The `viewed` to `previewed` and
  `received` to `revealed` rename is the planned first use of a
  `Familia::Migration::Model` with schema validation hooks (see
  `docs/specs/schemata/schema-target-architecture.md`).
- **`with_migration_fields` and the per-model `migration_fields`
  features** carry v1 identifiers, `migration_status`, `migrated_at`, and
  an `_original_object` hashkey holding a RESTOREd copy of the v1 record.
  They belong to the 0.23 to 0.24.5 upgrade. The removal checklist is in
  `lib/onetime/models/features/with_migration_fields.rb`. The upgrade
  pipeline itself was removed from `main` and lives at the `v0.24.5` tag;
  see `scripts/upgrades/README.md`.

## Auth database (Sequel)

`apps/web/auth/migrations/` holds numbered Sequel migrations for the
Rodauth database, used only when `AUTHENTICATION_MODE=full`. They run
automatically at boot through `Auth::Migrator.run_if_needed` using
`AUTH_DATABASE_URL_MIGRATIONS` (elevated privileges) when set, with a
PostgreSQL advisory lock so concurrent instances do not race. SQLite has
no advisory lock: single-instance deployments only, stop the old instance
before starting the new one.

Two examples include data transformations:
`007_normalize_customer_emails.rb` supports `DRY_RUN=1` and updates SQL
emails and the Redis email index. SQL duplicates skip SQL normalization
without aborting the migration; Redis duplicates skip individual entries.
`008_issuer_scoped_identities.rb` changes the schema and backfills
`account_identities`, documenting why pre-existing rows receive the `''`
issuer sentinel. Parameterized, operator-run repairs of auth data do
not belong in this directory; they are `Auth::Operations` classes with a
`bin/ots` command in front, as `sso backfill-issuer`,
`customers role reconcile`, `customers normalize-emails`,
`customers prune-closed-accounts`, `customers prune-unverified-accounts`,
`customers clear-pending-passwords` and `customers finish-closures` are. See the
[auth migration guide](../../apps/web/auth/migrations/README.md).
`customers unproven-passwords` is a report next to them and repairs nothing.

### Mixed-case SSO account emails (`bin/ots customers normalize-emails`)

SSO sign-ins before #4726 stored the identity provider's casing in
`accounts.email` while the Redis customer email index was keyed by the
lowercase address, so every exact `Customer.find_by_email(account[:email])`
reader (new-login alerts, MFA, active sessions, account teardown, re-auth
offers) misses the customer for those rows. Migration 007 cannot be rerun
and wrote Redis raw (see
[raw-email-field-serialization](../runbooks/raw-email-field-serialization.md));
this command goes through `Auth::Operations::Customers::ChangeEmail` for
each row instead.

```bash
bin/ots customers normalize-emails              # dry run: one line per mixed-case row
bin/ots customers normalize-emails --json       # {dry_run, stats, rows, last_account_id}
bin/ots customers normalize-emails --confirm    # apply
bin/ots customers normalize-emails --limit 100 --confirm                  # first batch
bin/ots customers normalize-emails --limit 100 --after-id 4821 --confirm  # next batch
```

Each row ends as `normalized`, `skipped_fold_unstable` (lowercasing would
rewrite the address, e.g. `ß`), `skipped_sql_collision` (another accounts
row, live or closed, holds the lowercase address), `skipped_index_collision`
(the Redis index maps it to a different customer, the duplicate 007 left),
`skipped_no_customer`, or `error`; the run continues past every one of
them. Normalized rows are not selected again; refused and errored rows are
reported on every run until an operator resolves them. A `--limit` run
therefore keeps returning the same low-id refusals, so each limited run
prints the `--after-id` (the last account id it processed) to resume past
them; `--after-id N` processes only rows with id > N (the collision scan still covers every row). The exit code is 1 when
any row ended as `error`, after the full report is printed. Sessions,
verification and notifications are untouched. Collisions are never merged:
decide which account keeps the address and use `bin/ots customers
change-email` on the other. Addresses in the output and the log are
obscured.

An `error` row whose detail says nothing was written (the compare-and-set
matched no row) is untouched and is selected again once its cause is fixed.
An `error` row reporting `ChangeEmail returned :partial` is different: the
accounts row may already be lowercase while the Customer record is not, and
because this command selects by the SQL bytes it never revisits that row.
Run `bin/ots customers doctor <extid>` on it before re-running.

`customers doctor` reports both shapes as `:auth_email_not_canonical`
(report-only, severity high), naming the store that holds the non-canonical
bytes: a mixed-case accounts row points at this command and is clean after
the run; a lowercase accounts row over a mixed-case Customer record (the
`:partial` residue above) points at `bin/ots customers change-email`. Its
`:auth_email_drift` check compares the two stores case-insensitively on
purpose and never fires on either shape. The dry run is the row-by-row
before/after check.

### Closed account rows (`bin/ots customers prune-closed-accounts`)

For the 0.26.19 cleanup, preview and then confirm `prune-closed-accounts`
before running `finish-closures`. Export authentication audit records first
if retention requirements need them; the cleanup deletes them.

Before #4819, closing an account (self-service or administrative) set the
Rodauth `accounts` row to status 3 (Closed) and kept every
`account_authentication_audit_logs` row for it: the plaintext email plus a
per-event record of client IP, user agent and correlation id, with no
expiry, for an account whose Customer record was already deleted. Closure
now deletes the row and its audit log as the last statements of Rodauth's
`close_account` transaction (the `delete_account` override in
`apps/web/auth/config/hooks/account.rb`), and administrative purges delete
them in `TeardownAccount`. This command removes the rows that predate the
change, through `Auth::Operations::Customers::PruneClosedAccounts`.

```bash
bin/ots customers prune-closed-accounts              # dry run: counts only
bin/ots customers prune-closed-accounts --json       # {dry_run, accounts, rows, marked}
bin/ots customers prune-closed-accounts --confirm    # delete
```

Every status-3 row is a candidate: signup ignores closed rows and the
partial unique index on `accounts.email` does not cover them. One kind still
means something: a closure before #4819 that stopped after closing the row
and before deleting the Customer record left that record behind, and the
closed row was its only tombstone (`sync-auth-accounts` skips any customer
whose extid is on a row). Before the rows go, every Customer a closed row
still names is marked as closing, dated from the row's `updated_at` (the
time it closed); the report counts them as `marked`, and `customers
finish-closures` finishes them afterwards. The live run deletes, inside one
transaction, every row in `RemoveAuthenticationData::DEPENDENT_TABLES` that
references a closed account (the audit log, plus any credential row an
interrupted closure left), then the `accounts` rows. The closed ids are read once and locked, and every
delete is keyed on that list (500 ids per statement), so the rows locked and
the rows deleted are the same set; a row closed during the run is left for
the next one. The same statements run on PostgreSQL and SQLite. Run it once
after upgrading; re-running reports nothing to prune. Export the audit rows
first if a compliance requirement needs them; nothing keeps them after the
run.

### Unverified accounts without a customer record (`bin/ots customers prune-unverified-accounts`)

Full auth mode only. Release 0.27.0 used a Redis key TTL to expire the customer
record of an account that was never verified. The Rodauth `accounts` row, its
verification key and the `customer:email_index` entry stayed behind. The
expiry of unverified accounts (`Auth::Operations::Customers::ExpireUnverified`)
finds an account through its customer record and does not see these rows. This
command deletes them, through
`Auth::Operations::Customers::PruneUnverifiedAccounts`.

```bash
bin/ots customers prune-unverified-accounts              # dry run: one line per row
bin/ots customers prune-unverified-accounts --json       # {dry_run, period, results}
bin/ots customers prune-unverified-accounts --confirm    # delete
```

A row is deleted only when its status is 1 (Unverified), its `created_at` is
longer ago than `AUTH_UNVERIFIED_ACCOUNT_TTL` by the database's clock, and no
customer record exists under its `external_id` or its address. With a TTL of
0 no row is selected. Each row goes in a transaction of its own, which ends
with a second lookup of the customer record: a record that Resend created in
the meantime keeps the row. A lookup that fails stops the run and keeps the
row. A row is reported as `blocked`, and the exit code is 1, when its address
cannot be released from the email index. Review the dry run first: a process
that reads the wrong Redis database finds no customer record for any row.

The default workspace of such an account is not touched.
`bin/ots organizations doctor --all` lists it, and while it exists a new
account with the same address gets no default workspace. Run the command once
after upgrading from 0.27.0; re-running reports nothing to prune.

### Passwords of pending sign-ups (`bin/ots customers clear-pending-passwords`)

Full auth mode only. Release 0.27.0 stored the password at sign-up. Since
0.27.1 the owner chooses it with the emailed link. The password of a sign-up
that is still pending is replaced at that moment, or removed when the link is
redeemed with a passkey or when an SSO sign-in or an operator verifies the
account. Until then it stays in the auth database, also after an upgrade. This
command deletes the passwords of all pending sign-ups, through
`Auth::Operations::Customers::ClearPendingPasswords`.

```bash
bin/ots customers clear-pending-passwords              # dry run: one line per account
bin/ots customers clear-pending-passwords --json       # {dry_run, results}
bin/ots customers clear-pending-passwords --confirm    # delete; cannot be undone
```

Running it is optional, because these passwords do not work after the account is
verified either. Run it after the last 0.27.0 process has stopped, since one that
still runs stores a password for each new sign-up.

A pending sign-up is an account with status 1 (Unverified) and a row in
`account_verification_keys`. Only a sign-up makes that row, and redeeming the
emailed link deletes it. These accounts therefore keep their password, here and
when an operator verifies them:

- one that is verified already;
- one made by `bin/ots customers create --no-verified`, which signs in with the
  password the operator chose;
- one an operator un-verified after its owner had verified it;
- one that signed up in simple auth mode, whose password is on the customer
  record and works after an operator verifies the account, as it does in simple
  mode.

A verification by an operator leaves the row in place. If that account becomes
unverified again, because an operator un-verifies it or changes its email
address, it counts as pending again. A password its owner has chosen since is
then deleted by this command or by the next verification by an operator, and the
owner needs the password reset, which passkey-only and SSO-only installs do not
serve. `bin/ots customers verify` says when it removed a password, and the audit
event has `sign_up_password_removed`.

Each account is locked and read again before its password is deleted, so the
site can stay in use during the run. Each deletion is logged, so a run that
stops part way leaves a record.

Migration 016 deleted the hashes of all unverified accounts in the 0.27.1
release candidates and is now empty.

### Passwords of accounts that are open already (`bin/ots customers unproven-passwords`)

Full auth mode only. Read-only: it has no `--confirm`. Release 0.27.0 and
earlier kept the password of the sign-up when something other than the emailed
link opened the account, so a password can be from someone who never proved the
address. `clear-pending-passwords` does not touch such an account, because it is
verified. This report lists them, through
`Auth::Operations::Customers::UnprovenPasswords`.

```bash
bin/ots customers unproven-passwords           # the accounts, with the reason for each
bin/ots customers unproven-passwords --json    # {accounts, left_out, without_customer, without_evidence}
```

An account is listed when it is verified, has a password, and has one of these:

- an SSO identity;
- `verified_by` "sso" on the customer record, and no SSO identity left;
- a sign-up with an invitation, on the customer record;
- `verified_by` "autoverify" on the customer record: a sign-up in simple auth mode
  that asked for no verification;
- a row in `account_verification_keys`, which a verification by an operator
  leaves in place;
- none of these, but `Account created` in the audit log without
  `Account verified`. This finds sign-ups in full auth mode without verification,
  and accounts whose SSO identity was removed.

The other values of `verified_by` are no reason. `cli_provision` and
`colonel_admin` can be on an account whose password an operator chose with
`customers create`, and `legacy` says that it is not known how the account was
verified.

It is left out, and counted, when the audit log has `Password reset completed`
or `Account verified`. Only a row that is there counts, because the audit log
can be trimmed and has nothing from simple auth mode. `Password changed` is shown
but does not count: the change asks for the earlier password.
`account_password_hashes.created_at` is shown as the date a password was first
stored; a later password keeps that date.

The list does not show who chose a password. An owner who signed up with one and
used SSO later is listed as well, and so is each invitation sign-up made after
the upgrade. An owner who followed the emailed link of a sign-up that was not
theirs is not found: that account looks like any other.

Two more groups are counted and not listed. An account is in one of them at most:

- `without_customer`: no customer record, no proof in the audit log, and nothing
  else lists the account. It cannot be checked for an invitation, for
  `verified_by` or for a password from simple auth mode. If you did not expect
  that, check that the command reads the right Redis database.
- `without_evidence`: a password and a customer record, but none of the reasons
  above, and no sign-up, emailed link or password reset in the audit log. After a
  change from simple to full auth mode the number can be large, because accounts
  that were verified in simple auth mode are normally in it. So are accounts from
  `customers create`. A sign-up from simple auth mode that an operator verified
  is in it too, and its password can be from someone else.
  `bin/ots customers show EMAIL` prints `verified_by`; "email" there says that the
  address was proven, not who chose the password. When in doubt, have the owner
  reset the password. The account is then not counted for as long as the audit log
  has the reset.

The report changes no account or customer data. Like every `bin/ots` command, its
start stores the check value of `SECRET` if the Redis database has none. So run
it with the `SECRET` of the install.

### Interrupted closures (`bin/ots customers finish-closures`)

Export `AUTHENTICATION_MODE=full` or `AUTHENTICATION_MODE=simple` to match the
installation before confirming cleanup. The shipped containers export this
setting; other CLI environments must supply it. With the variable unset,
the CLI defaults to simple mode, previews without checking authentication
accounts, and refuses `--confirm`. Do not select simple mode to bypass this
check on a full-mode installation: a closure whose authentication transaction
rolled back must not be purged as an interrupted closure.

A closure marks the Customer record (`closure_started_at`) just before it
removes the sign-in, and a completed closure deletes the record with it. A
closure that stopped in between (a partial organization cleanup that still
committed, a Redis failure during the record deletion) leaves the record in
Redis, marked, with no `accounts` row. `customers diagnose` reports it as
`:closure_interrupted`, `customers doctor` as `closure_interrupted`, and
`customers sync-auth-accounts` skips it rather than give it a live auth
account again. This command finds every such record and purges it through
`Auth::Operations::Customers::FinishClosures`, which runs the same audited
`Customers::Purge` as `bin/ots customers purge ID`.

```bash
bin/ots customers finish-closures                       # dry run: one line per record
bin/ots customers finish-closures --json                # {dry_run, candidates, results}
bin/ots customers finish-closures --confirm --reason "Ticket 123"  # purge
```

A record is selected when it is marked, the marker is older than 15 minutes
(a younger one can belong to a closure still running), and, in full mode,
no open `accounts` row carries its extid. A marked record with an open row
is a closure whose transaction rolled back: the account is live, so it is
never purged here; `customers doctor` reports it as `closure_rolled_back`
and `--repair` clears the marker. Each purge runs the purge preflight, so a
record that now has blockers is refused, reported with its blockers, and
left as it is; the exit code is then 1.

A new sign-up with the address of such a record does not wait for this
command: it finishes the closure itself (the same purge, attributed to the
record) and gets a new record, on the password path and on a first SSO
sign-in. A customer record that is not marked is not finished or replaced:
sign-up with its address creates nothing, and a first SSO sign-in is answered
as one that finds an existing account.

## Moving keys between Redis databases or instances

[`Onetime::Services::RedisKeyMigrator`](../../lib/onetime/services/redis_key_migrator.rb)
selects COPY for different databases on the same instance, or pipelined
DUMP/RESTORE for cross-instance transfers. These paths copy keys with their
TTLs and report statistics. A retained MIGRATE fallback defaults to copy
mode, but can delete source keys when called with `copy_mode: false`.
The service has no CLI; use it from a console or script after checking the
selected strategy and options.

## Choosing

- Data is wrong in a way tied to a specific release change, and every
  install upgrading past that release must apply the fix once: Familia
  migration in a dated `migrations/` folder, with a tryout and a changelog
  fragment telling operators to run it.
- Data drifts continuously because of TTL expiry, partial writes, or
  external systems: maintenance job with `auto_repair` off until the audit
  report is understood, or a `bin/ots migrations` reconcile command over
  the same operation.
- Old values need to converge but nothing breaks meanwhile: read-path
  tolerance first, then a nightly chore. Before deleting either, check
  complete scans for errors and remaining legacy records, and confirm
  that active writers no longer produce the old format. Zero modified
  records in a limited scan is not enough.
- A single record or a handful: console, narrowest write primitive,
  `refresh!` to confirm.

For framework details, see `docs/guides/feature-migrations.md`,
`docs/guides/feature-housekeeping.md`, and `docs/migrating/v2.10.md` in the
[Familia repository](https://github.com/delano/familia). These files and the
behavior described here were checked against Familia 2.12.0, the version in
this repository's lockfile.
