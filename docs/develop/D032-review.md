# D032 follow-up · A guarded navigation can lose to the burn redirect

Reviewed [D032](D032.md) on `c4d3c86188a8bc32b1056cb5e30fc30e21ac8e15` plus its six prerequisites. The [increment](D032-review.patch) applies after D032. All calls used the synthetic Axios adapter and Vue memory router. No live data or system interactions.

## Findings

**POST-R1 · Reproduced and addressed.** Both forms submitted a mocked POST. A global guard registered before mounting then delayed navigation. A 200 response arriving during that delay triggered `/receipt/first?ts=…`, replacing the pending destination. The initial four delayed cases failed on D032 (4 failures in 20 examples). Expanding the matrix to include identifier, query and hash changes gave 10 failures in 28. All ten delayed cases failed.

The increment installs a per-router counter in `src/router/index.ts` before the app registers its asynchronous guards. The observer stores only a number and returns no routing decision. The composable compares that count with the count at submission before initiating a timestamped redirect. This covers updates to a route that reuses the same component. A component leave hook alone would miss those. If a user starts navigating after submission, the new destination takes precedence. The POST can still complete, and if navigation is cancelled the successful response leaves the current receipt visibly terminal with the form removed.

**POST-R2 · Existing D032 behavior confirmed.** A direct store reset on a still-mounted page superseded both 200 and 503 responses from the earlier submission. All four cases passed before and after this increment. They assert the original URL, empty record and details, no form, no follow-up GET, no notification and no error log.

## Final checks

The 32 mounted examples cover both the embedded and dedicated forms. In each layout the pending destinations include allowed and cancelled navigation to `/away`, a second receipt identifier on the same route, `?tab=2`, and `#timeline`. Separate controls settle the query and hash navigations before resolving the POST. The receipt view stays mounted for those incidental changes. The dedicated burn page remounts and its second GET is mocked as already burned. The suite also covers fresh `ts` loads, prior cancellation before submitting, the existing timestamped redirect, a current failure and a newer receipt already displayed.

The observer detects navigations when they reach its global guard. The tests did not cover a delay in an earlier component leave guard or navigation already in progress before submission. The controls use a successful POST during the pending guard. A late rejection after a completed reset or newer GET is covered separately.

[D042](D042.md) covers the reverse order, with navigation already pending
at submission. [D044](D044.md) confirms both controls are clickable while
the route waits in a real browser.

## Replay

Use a test-mode checkout with D032 and its prerequisites applied. The first step applies just the new tests and their observer import for a negative control. The four completed query and hash cases were added after the reported 28-case control, so the final file contains 32 examples.

```sh
export PATH="$HOME/Library/pnpm/.tools/pnpm/11.10.0/bin:$PATH"
test -f .test-mode || exit 1
git --no-pager apply --include=src/tests/components/ReceiptBurnNavigation.spec.ts --include=src/router/navigationAttempts.ts tasks/develop/D032-review.patch
pnpm exec vitest run src/tests/components/ReceiptBurnNavigation.spec.ts --maxWorkers=1
git --no-pager apply --exclude=src/tests/components/ReceiptBurnNavigation.spec.ts --exclude=src/router/navigationAttempts.ts tasks/develop/D032-review.patch
pnpm exec vitest run src/tests/components/ReceiptBurnNavigation.spec.ts src/tests/components/ReceiptNavigation.spec.ts src/tests/components/ShowReceiptResponses.spec.ts src/tests/components/BurnSecretResponses.spec.ts src/tests/composables/useReceipt.spec.ts src/tests/stores/receiptStore.spec.ts src/tests/router/viewKey.spec.ts src/tests/router/guards.routes.spec.ts src/tests/apps/secret/routes/receipt.spec.ts --maxWorkers=1
pnpm exec eslint src/router/index.ts src/router/navigationAttempts.ts src/shared/composables/useReceipt.ts src/tests/components/ReceiptBurnNavigation.spec.ts
```

The final combined run passed **245 of 245** across nine files. ESLint reported seven warnings and no errors. Git whitespace and forward and reverse application checks passed. Type checks are reserved for the coordinated replay.
