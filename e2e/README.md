# E2E Testing

Playwright-based end-to-end tests. See `playwright.config.ts` for configuration.

## Directory Structure

| Directory | Requires | Description |
|-----------|----------|-------------|
| `all/` | Nothing | Public pages, anonymous flows |
| `i18n/` | A production build served with `I18N_ENABLED=true` | Locale loading: lazy locale chunks, first content in the requested language |
| `full/` | Auth session, full auth mode | Signed-in workspace. Needs `TEST_USER_EMAIL` and `TEST_USER_PASSWORD`, and a server in full auth mode whose new accounts can sign in without verifying email (see [CI](#ci) for the server env) |
| `full-billing/` | Auth + billing | Requires billing.yaml config |

## Running Tests

```bash
# Dev server (terminal 1)
pnpm run dev

# Run tests (terminal 2)
PLAYWRIGHT_BASE_URL=http://localhost:5173 pnpm test:playwright e2e/

# Or against production build
PLAYWRIGHT_BASE_URL=https://dev.onetime.dev pnpm test:playwright e2e/

# Specific test file
pnpm test:playwright e2e/full/scope-switcher.spec.ts

# With headed browser for debugging
pnpm test:playwright e2e/ --headed --project=chromium

# Interactive UI mode
pnpm test:playwright e2e/ --ui
```

## Debugging

```bash
# Generate traces on failure
pnpm test:playwright e2e/ --trace=on --reporter=html
pnpm playwright show-trace test-results/*/trace.zip

# Pause test for inspection
await page.pause();  # Add to test code

# Generate selectors interactively
pnpm playwright codegen http://localhost:3000
```

## Locator Strategy

Prefer user-facing locators first, fall back to `data-testid` when no stable text or role is available:

1. **`getByRole()`** - Accessible, semantic (buttons, links, headings)
2. **`getByText()`** - User-visible, but may break with i18n
3. **`getByTestId()`** - Stable, immune to styling changes
4. **CSS selectors** - Last resort, fragile

### Test ID Convention

Use `data-testid` attributes on elements tests interact with:

```vue
<button data-testid="save-button">Save</button>
<div :data-testid="`org-card-${org.extid}`">...</div>
```

```typescript
// In tests
page.getByTestId('save-button')
page.locator('[data-testid^="org-card-"]')  // Prefix match
```

**Conventions:**
- Place on the semantic element the test cares about, not wrapper divs
- Keep values short and hierarchical: `checkout/form/submit`
- Never reuse the same value for elements that can coexist
- Never use `data-testid` for styling or behavior—only tests
- **Components with a `testid` prop** (`EmptyState`, `CopyButton`, `CopyToClipboardButton`):
  use the prop, not the HTML attribute. `data-testid="foo"` on these components gets
  swallowed by Vue's attribute priority—the explicit `:data-testid="testid"` binding in
  the template wins, and since the prop is undefined, nothing renders.
  ```vue
  <!-- WRONG: silently lost -->
  <EmptyState data-testid="my-empty">

  <!-- RIGHT: renders on the DOM -->
  <EmptyState testid="my-empty">
  ```

**Skip testids on:**
- Purely decorative elements (icons, dividers, background shapes)
- Wrapper divs that exist only for layout — target the interactive child instead
- Elements already reachable via `getByRole()` or `getByText()` with stable values

## Environment Variables

| Variable | Description |
|----------|-------------|
| `PLAYWRIGHT_BASE_URL` | Target URL (e.g., `http://localhost:3000`) |
| `TEST_USER_EMAIL` | Auth user for `full/` tests |
| `TEST_USER_PASSWORD` | Auth password for `full/` tests |
| `PLAYWRIGHT_HEADLESS` | Set `false` for headed debugging |
| `E2E_DIAGNOSTICS_ENABLED` | Set `true` to let the auto-started server report to Sentry (default: off) |
| `E2E_CUSTOM_DOMAINS` | Comma-separated names of the custom domains on the test account; runs the custom-domain suites (`support/env.ts`) |
| `E2E_SSO_UI` | The target has SSO configured (sign-in buttons, org SSO); runs the SSO suites |
| `TEST_MFA_USER_EMAIL`, `TEST_MFA_USER_PASSWORD`, `TEST_MFA_SECRET` or `TEST_MFA_OTP` | An MFA-enrolled account; runs `full/mfa-bootstrap-reactivity.spec.ts` |

No CI lane sets the last three. The suites they gate are listed in
[QUARANTINE.md](./QUARANTINE.md).

### Diagnostics are off in test servers

An e2e run provokes errors on purpose, and a locally booted server inherits
your shell. If that shell exports `DIAGNOSTICS_ENABLED=true` and a real
`SENTRY_DSN` for your dev server, those errors used to land in the production
Sentry project. Three guards now prevent it, and none changes a production
boot:

- **The server Playwright starts itself** (no `PLAYWRIGHT_BASE_URL`) is given
  `DIAGNOSTICS_ENABLED=false`, whatever the shell says. Set
  `E2E_DIAGNOSTICS_ENABLED=true` to opt back in, for example to test the Sentry
  wiring against a scratch project.
- **Any other local server** is checked before any test runs: global setup
  reads its bootstrap `d9s_enabled` and aborts the run if diagnostics are on
  (`support/diagnostics-guard.ts`). That covers a server Playwright reuses
  (outside CI, anything already answering on `localhost:7143` is reused
  instead of spawned, so the setting above never reaches it) and a server
  named by a local `PLAYWRIGHT_BASE_URL` (loopback, `*.localhost`, or
  `dev.onetime.dev`). The same `E2E_DIAGNOSTICS_ENABLED=true` skips the check.
- **Any server booted with `RACK_ENV=test`** ignores `DIAGNOSTICS_ENABLED`
  unless `DIAGNOSTICS_ENABLED_IN_TEST=true` is also set
  (`Onetime::Config.diagnostics_enabled?`). This covers backend and frontend:
  the frontend SDK follows the same flag.

A `PLAYWRIGHT_BASE_URL` on any other host (staging, a smoke target) is
treated as a real deployment, where diagnostics may be on by design, so no
guard applies to it.

Parallel sign-ups no longer need `--workers=1` against a SQLite authdb
(`Auth::Database.connect`).

## CI

Container E2E is the `container-e2e` job of the GitLab pipeline
(`.gitlab/ci/images.yml`). It runs the image the pipeline built in three
lanes, each a job of its own with its own Valkey container
(`bin/oci e2e <lane>`, `tools/oci/e2e.sh`):

| Job | Server | Suite |
|-----|--------|-------|
| `container-e2e: [simple]` | `AUTHENTICATION_MODE=simple` | `e2e/all/` |
| `container-e2e: [full]` | `AUTHENTICATION_MODE=full`, SQLite authdb, `AUTH_VERIFY_ACCOUNT_ENABLED=false`, `CREATE_ACCOUNT_RATE_LIMIT_ENABLED=false`, `ENABLE_ORGS=true` | `e2e/full/` (the `setup` project signs up an ephemeral `TEST_USER_*` account first) |
| `container-e2e: [i18n]` | `AUTHENTICATION_MODE=simple`, `I18N_ENABLED=true` | `e2e/i18n/` (the `i18n` project) |

Each lane fails on any failed test and on any test that passed only on retry
(the flaky gate).

The lanes do not gate a merge. They run, and a failed lane fails the
pipeline, in the nightly pipeline, in tag pipelines and in pipelines started
by hand (`container-e2e-checks` in `.gitlab/ci/rules.yml`). In a merge
request the job is manual and allowed to fail, and it is offered only when
the merge request is not a draft and changes the pipeline or one of the
job's paths (the `container-e2e` list in the same file). A change that
merged has passed these lanes only once a later nightly pipeline has.

`.github/workflows/e2e.yml` has the same three lanes for GitHub, where they
run for a pull request or when started by hand. Merge requests are on
GitLab, so that workflow is not part of merging a change.

Tests that cannot run in a lane are `test.fixme` or env-gated and listed in
[QUARANTINE.md](./QUARANTINE.md); a runtime `test.skip` on a DOM probe is not
allowed.

On failure, the job's artifacts, kept for seven days, have:
- `e2e/test-results/` for screenshots, traces and videos
- `e2e/playwright-report/` for the HTML report
- `tmp/e2e-container-logs/` for the app and Valkey logs
