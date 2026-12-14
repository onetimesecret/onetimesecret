# Independent review of the initial D029 candidate

The [seven controls](checks/HeaderOverrides.spec.ts) mounted the real
MastHead and logo components on synthetic data at c4d3c86188. Four passed
before D029 and five passed with patch SHA-256
`c04029668c39a6324067c39676b149717b14da1f7f38a79d49f853e01a842743`.

* **BR-R1** · On canonical, selecting DefaultLogo.vue explicitly replaced the
  operator's SVG image. The new fallback mark took the displaced image alt
  “Operator picture” instead of “Harbor Desk”. Use the install alt only for
  its own asset. The explicit caller label, install image and caller image
  controls passed. I found no live caller forcing this combination.
* **BR-R2** · A synthetic custom domain with a three-space description and
  display domain vault.example gave a blank SVG name and a sign-in title
  ending in spaces. Choose a nonblank description, then domain, then neutral
  fallback. D029 fixed the empty string and ordinary tenant description
  controls. These are component inputs, not evidence about stored records.

The historical translated wordmark in #3571 remains distinct from both
cases. These checks exercised accessible names and a title.

```sh
test -f .test-mode || exit 1
export PATH="$HOME/Library/pnpm/.tools/pnpm/11.10.0/bin:$PATH"
cp tasks/develop/checks/HeaderOverrides.spec.ts src/tests/components/HeaderOverrides.spec.ts
pnpm exec vitest run src/tests/components/HeaderOverrides.spec.ts --maxWorkers=1
git --no-pager apply tasks/develop/D029.patch
pnpm exec vitest run src/tests/components/HeaderOverrides.spec.ts --maxWorkers=1
```

## Reconciliation

Both BR-R1 and BR-R2 passed after applying the
[review correction](D029-review.patch). The original seven tests and
44 tests in the revised header suite passed together. The correction
checks the displayed asset before using the installation alt and trims
both description and domain before selecting the fallback.

```sh
git apply tasks/develop/D029-review.patch
pnpm exec vitest run src/tests/components/HeaderOverrides.spec.ts src/tests/shared/components/layout/MastHead.locales.spec.ts --maxWorkers=1
```
