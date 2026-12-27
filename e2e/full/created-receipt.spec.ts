// e2e/full/created-receipt.spec.ts
import { randomUUID } from 'node:crypto';
import { expect, test } from '@playwright/test';

test.use({ trace: 'off', screenshot: 'off', video: 'off' });

test('the first Copy reached by keyboard belongs to the link created here', async ({ page }) => {
  const now = Math.floor(Date.now() / 1000);
  const makeRow = (created: number) => ({
    shortid: 'receipt',
    secret_shortid: 'link',
    state: 'new',
    secret_ttl: 300,
    receipt_ttl: 600,
    lifespan: 300,
    shared: null,
    previewed: null,
    revealed: null,
    burned: null,
    show_recipients: false,
    has_passphrase: false,
    is_previewed: false,
    is_revealed: false,
    is_burned: false,
    is_destroyed: false,
    is_expired: false,
    is_orphaned: false,
    identifier: randomUUID(),
    key: randomUUID(),
    secret_identifier: randomUUID(),
    created,
    updated: now,
  });
  const own = makeRow(now - 1);
  const other = makeRow(now);
  let created = false;
  let copiedOwn = false;
  await page.exposeFunction('checkCopy', (value: string) => {
    copiedOwn = value.endsWith(`/secret/${own.secret_identifier}`);
  });
  await page.addInitScript(() => {
    Object.defineProperty(navigator, 'clipboard', {
      value: {
        writeText: (text: string) =>
          (window as Window & { checkCopy: (text: string) => Promise<void> }).checkCopy(text),
      },
    });
  });

  // The other tab's newer receipt is already first when our reply arrives.
  await page.route('**/api/v3/receipt/recent*', (route) => {
    const records = created ? [other, own] : [];
    const details = { type: 'list', since: now - 2, now, has_items: created };
    return route.fulfill({ json: { records, details, count: records.length } });
  });
  await page.route('**/secret/conceal', (route) => {
    created = true;
    const record = {
      receipt: { identifier: own.identifier, shortid: own.shortid },
      secret: { identifier: own.secret_identifier, shortid: own.secret_shortid, secret_ttl: 300 },
      share_domain: null,
    };
    return route.fulfill({ json: { record } });
  });

  await page.goto('/dashboard');
  const stay = page.getByRole('checkbox', { name: 'Stay on page' });
  await stay.check();
  const editor = page.getByRole('textbox', { name: 'Secret content' });
  await editor.fill(randomUUID());
  await editor.press('Control+Enter');
  const receipts = page.locator('section[aria-labelledby="recent-secrets-heading"]');
  const copy = receipts.getByTitle('Copy to clipboard', { exact: true }).first();
  await expect(copy).toBeVisible();
  await stay.focus();
  for (let i = 0; i < 6 && !(await copy.evaluate((el) => el === document.activeElement)); i++) {
    await page.keyboard.press('Tab');
  }
  await expect(copy).toBeFocused();
  await page.keyboard.press('Enter');
  await expect.poll(() => copiedOwn, { timeout: 2000 }).toBe(true);
  // The two receipts share a short ID. The confirmation must identify this tab's row.
  const reference = own.identifier < other.identifier ? '#receipt-1' : '#receipt-2';
  await expect(receipts.locator('li a[aria-label]').first()).toHaveText(reference);
  await expect(copy).toHaveAccessibleDescription(`Secret ${reference} created successfully!`);
});
