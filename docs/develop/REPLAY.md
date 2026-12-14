# Combined candidate replay · 2026-12-12

Reference revision `c4d3c86188a8bc32b1056cb5e30fc30e21ac8e15` on develop.
Use a fresh disposable test copy of that revision, with this local
`tasks/develop/` folder copied into it. These commands apply local
proposals to **that copy**. Start with [test mode](README.md#replay).
Each case report gives a smaller before-and-after check.

This is the **first replay**. The [later guide](PASS2.md) covers the
expanded groups, independently usable exports and combined checks.

## Reviewed selection

D006 replaces D002 for this run. D005 is the separate null experiment
against D002. D008 shares the D004 patch. D012 is conditional and is
included to test interactions with the two other DNS changes.
[D015](D015.md) precedes the extra history test in D016. D017 covers
partial input, D020 extends D007 and D018 follows the three earlier DNS
patches. [D021](D021.md) scopes a test stub. Exclude its diagnostic delay.

```sh
test -f .test-mode || exit 1
test "$(git --no-pager rev-parse HEAD)" = c4d3c86188a8bc32b1056cb5e30fc30e21ac8e15 || exit 1
git --no-pager diff --quiet && git --no-pager diff --cached --quiet || exit 1
for id in D007 D011 D003 D004 D009 D012 D006 D013 D015 D016 D017 D020 D018 D021
do
  git --no-pager apply --check "tasks/develop/$id.patch" || exit 1
  git --no-pager apply "tasks/develop/$id.patch" || exit 1
done
git --no-pager diff --check
cp tasks/develop/checks/DevelopBranding.spec.ts src/tests/components/
cp tasks/develop/checks/LinkSsoResponses.spec.ts src/tests/components/
pnpm run locales:sync
```

## Results

The [reviewed set](REVIEW.md) applied together and matched the tested copy.
The frontend run included the final D020 assertions. The only subsequent
change, D021, affects a Ruby example. Both Ruby selections ran with D021.
No branch was updated.

| Command group | Observed |
|---|---|
| Vue, generated schema and contract tests | 847 passed, 2 skipped across 31 files |
| Simple lane, 76 mounted creation cases and 18 sender configuration GET examples | 94 passed |
| Unit lane, provider probes, strategies, operations, workers, validation and serializers | 377 passed |
| Application and test TypeScript projects | Both passed |

The two Ruby runs use disjoint examples. Earlier isolated test counts
overlap the combined run and should not be added to it. The full unit
lane in [D004](D004.md) covered the earlier DNS patch alone. The original
watchdog failure, unchanged rerun and delayed control are in [D021](D021.md).

The earlier run through D013 (the first eight patches) passed 834 frontend
checks with two skips, 65 mounted API examples, 365 unit examples and the
test type check. It recorded zero RuboCop offenses in the model and 252
in the sender-config integration file, matching the original counts.

## Validation commands

```sh
env -u API_V3_SCHEMA_CAPTURE_DIR pnpm exec vitest run \
  src/tests/apps/session \
  src/tests/components/LinkSsoResponses.spec.ts \
  src/tests/components/DevelopBranding.spec.ts \
  src/tests/components/SecretPreview.spec.ts \
  src/tests/components/ImageUploadModal.spec.ts \
  src/tests/components/BrandFaviconField.spec.ts \
  src/tests/composables/useLinkSso.spec.ts \
  src/tests/composables/useMfa.spec.ts \
  src/tests/composables/useWebAuthn.spec.ts \
  src/tests/composables/useAuth.billing.spec.ts \
  src/tests/composables/useMagicLink.spec.ts \
  src/tests/apps/workspace/components/domains/DomainEmailDnsRecords.spec.ts \
  src/tests/composables/useEmailConfig.spec.ts \
  src/tests/stores/domainsStore.spec.ts \
  src/tests/schemas/api/v3-openapi-producer.spec.ts \
  src/tests/schemas/api/v3-operation-requests.spec.ts \
  src/tests/contracts/v3-http-producer-contract.spec.ts \
  --maxWorkers=2
tests/lanes/run simple --only apps/api/domains/spec/integration/simple/domain_sender_config_spec.rb:478 \
  --only tasks/develop/checks/creation_spec.rb \
  --only tasks/develop/checks/creation_options_spec.rb
tests/lanes/run unit \
  --only tasks/develop/checks/provider_records_spec.rb \
  --only spec/unit/onetime/mail/sender_strategies/ses_sender_strategy_spec.rb \
  --only spec/unit/onetime/mail/sender_strategies/lettermint_sender_strategy_spec.rb \
  --only spec/unit/onetime/mail/sender_strategies/smtp2go_sender_strategy_spec.rb \
  --only spec/unit/onetime/mail/sender_strategies/sendgrid_sender_strategy_spec.rb \
  --only spec/unit/onetime/operations/provision_sender_domain_spec.rb \
  --only spec/unit/onetime/jobs/workers/domain_validation_worker_spec.rb \
  --only spec/unit/onetime/jobs/workers/dns_record_check_worker_spec.rb \
  --only spec/unit/onetime/models/custom_domain/config_registry_serialize_mailer_spec.rb \
  --only apps/api/domains/spec/logic/sender_config/validate_sender_config_spec.rb
pnpm run type-check:tests
pnpm run type-check
```

## Known differences

The [D005](D005.md) null cases remain outside D006. The generated
TypeScript array behavior in [D010](D010.md) remains reproducible.
The [D014](D014.md) bundle scan intentionally reports remaining
translations. [D019](D019.md) records 12 cases where HTTP accepted a
body that schema validation rejected. These comparisons are separate
from the passing suites above.
All requests used synthetic inputs or stubs. No live services, external
SDK deployments or browser-based sign-ins were exercised.
