# D045 · Independent controls for receipt header navigation

**ENV-R1 · Addressed.** The original test restored two settings together. The [test-only increment](D045-review.patch) keeps the receipt's `displayNavigation: false` constant while changing the installation setting. The branded header showed two links by default, zero with navigation disabled and two on re-enable. Setting only the layout prop to true kept both links visible. Disabling the header removed the entire wrapper.

**Reconciliation.** This confirms ENV-1 for the operator setting and records the separate ENV-3 layout behavior. No runtime code, authorization or visibility rules changed in the increment. ENV-2 and ENV-4 in [D045](D045.md) are unaffected.

On a fresh copy, two of the three original cases failed before D045.
The first proposal passed 63 checks. The revised control passed with
D029 present and again on a clean copy with only D045 and its review
increment. All 107 checks in the six files listed in [D045](D045.md)
passed in the clean replay.

After applying D045 in a prepared test copy, run

```sh
test -f .test-mode || exit 1
export PATH="$HOME/Library/pnpm/.tools/pnpm/11.10.0/bin:$PATH"
git --no-pager apply --check --whitespace=error tasks/develop/D045-review.patch
git --no-pager apply tasks/develop/D045-review.patch
pnpm exec vitest run src/tests/shared/components/layout/HeaderNavigation.spec.ts --maxWorkers=1
```
