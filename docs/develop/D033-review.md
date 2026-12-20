# D033 · Review follow-up

The [review patch](D033-review.patch) applies after [D033](D033.patch) on
`c4d3c86188`. Six of the 20 expanded examples failed with the original
proposal. All 20 passed after this update. Both layouts used mocked writes
and synthetic content. No system clipboard or live service was used.

* **COPY-R1** · Four rendered Markdown cases gave generic manual-copy
  instructions. Formatted text can differ from the raw value. The new
  message interpolates the [Source control](../../src/apps/secret/components/SecretMarkdownContent.vue#L79)
  label. A delayed rejection leaves focus and the selected mode alone.
  The tests switch manually to Source and check the original text on
  denial and a successful retry.
* **COPY-R2** · Two pending-write checks found no busy indication. Both
  buttons now expose `aria-busy` and `aria-disabled`, with a wait cursor
  and reduced opacity. Two clicks produced one pending call. A new call
  succeeded after the first was rejected.
* **COPY-R3** · Late settlement could schedule a timer. [D038](D038.md)
  reproduces and corrects this separately in the shared helper.
* **COPY-R4** · Mounted compiled English messages and exercised German
  fallback to English for plain and Markdown guidance. The two new English
  keys have no German translation here. Loading all 30 locales does not
  establish translated coverage or actual screen-reader output.

## Replay

Use a fresh [test copy](README.md#replay). The first Vitest run is the
negative control. The original proposal and this patch include their
machine-generated English hashes. The authoring step
`pnpm run locales:hashes:apply` added one more key and changed no prior hashes.

```sh
test -f .test-mode || exit 1
export PATH="$HOME/Library/pnpm/.tools/pnpm/11.10.0/bin:$HOME/.rbenv/versions/3.4.13/bin:$PATH"
export UV_OFFLINE=1
git apply tasks/develop/D033.patch
pnpm run locales:sync
git apply --include='src/tests/*' tasks/develop/D033-review.patch
pnpm exec vitest run src/tests/components/RecipientCopyStatus.spec.ts --maxWorkers=1
```

```sh
git apply --exclude='src/tests/*' tasks/develop/D033-review.patch
pnpm run locales:sync
pnpm exec vitest run src/tests/components/RecipientCopyStatus.spec.ts --maxWorkers=1
```

The scratch tree also contained the unrelated D029 proposal. A separate
index containing only D033 above develop passed the incremental apply check.
