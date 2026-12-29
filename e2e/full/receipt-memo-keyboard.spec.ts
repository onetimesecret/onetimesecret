// e2e/full/receipt-memo-keyboard.spec.ts

import { randomUUID } from 'node:crypto';
import { expect, test, type Browser, type BrowserContext, type Request } from '@playwright/test';
import { closeContexts, signUpAndSignIn } from '../support/members';

function isMemoSave(request: Request) {
  return (
    request.method() === 'PATCH' && new URL(request.url()).pathname.startsWith('/api/v3/receipt/')
  );
}

async function openReceiptRow(browser: Browser, opened: BrowserContext[]) {
  // A new account has just this receipt, independent of other workers.
  const { page } = await signUpAndSignIn(browser, opened, 'memo-editor');
  await page.goto('/dashboard');
  await page.getByRole('textbox', { name: 'Secret content' }).fill(randomUUID());
  await page.getByTestId('split-button-submit').click();
  await page.waitForURL(/\/receipt\/[^/]+$/);
  await page.goto('/dashboard');

  const edit = page.getByTitle('Edit memo', { exact: true });
  const input = page.getByRole('textbox', { name: 'Edit memo' });
  return { page, edit, input };
}

test('a sender can retry an unconfirmed memo save by keyboard', async ({ browser }) => {
  const opened: BrowserContext[] = [];
  try {
    const { page, edit, input } = await openReceiptRow(browser, opened);
    let writes = 0;
    await page.route('**/api/v3/receipt/*', (route) => {
      if (!isMemoSave(route.request())) return route.continue();
      writes++;
      if (writes === 1) {
        return route.fulfill({ status: 200, contentType: 'text/html', body: '<html></html>' });
      }
      return route.continue();
    });

    await edit.press('Enter');
    await input.fill('Follow up');
    await input.press('Enter');
    await expect(page.getByRole('status').filter({ hasText: /please try again/i })).toBeVisible();
    await expect(input).toBeFocused();
    await expect(input).toHaveValue('Follow up');
    expect(writes).toBe(1);

    const saved = page.waitForResponse((response) => isMemoSave(response.request()));
    await page.keyboard.press('Enter');
    expect((await saved).ok()).toBe(true);
    await expect(edit).toBeFocused();
    await page.reload();
    await expect(edit).toContainText('Follow up');
    expect(writes).toBe(2);
  } finally {
    await closeContexts(opened);
  }
});

test('a sender can correct a receipt reference by keyboard before saving', async ({ browser }) => {
  const opened: BrowserContext[] = [];
  try {
    const { page, edit, input } = await openReceiptRow(browser, opened);
    let writes = 0;
    page.on('request', (request) => {
      if (isMemoSave(request)) writes++;
    });

    await edit.press('Enter');
    await input.fill('Follow up <CASE-246>');
    await input.press('Enter');
    await expect(input).toBeFocused();
    await expect(input).toHaveAccessibleDescription(/use plain text/i);
    await input.press('Tab');
    await expect(input).not.toBeFocused();
    await expect(input).toHaveValue('Follow up <CASE-246>');
    expect(writes).toBe(0);

    await input.press('Escape');
    await expect(edit).toBeFocused();
    await edit.press('Enter');
    await expect(input).toHaveValue('');

    const corrected = 'Follow up CASE-246';
    await input.fill(corrected);
    const saved = page.waitForResponse((response) => isMemoSave(response.request()));
    await input.press('Enter');
    expect((await saved).ok()).toBe(true);
    await expect(edit).toBeFocused();
    await page.reload();
    await expect(edit).toContainText(corrected);
    expect(writes).toBe(1);
  } finally {
    await closeContexts(opened);
  }
});

test('replacing one digit in a long receipt memo saves the whole correction', async ({ browser }) => {
  const opened: BrowserContext[] = [];
  try {
    const { page, edit, input } = await openReceiptRow(browser, opened);
    const prefix = 'a'.repeat(118) + 'CASE-246';
    await edit.press('Enter');
    await input.fill(prefix + '9');
    const initial = page.waitForResponse((response) => isMemoSave(response.request()));
    await input.press('Enter');
    expect((await initial).ok()).toBe(true);
    await page.reload();

    await edit.press('Enter');
    await expect(input).toHaveValue(prefix + '9');
    await input.press('End');
    await input.press('Shift+ArrowLeft');
    await input.press('8');
    await expect(input).toHaveValue(prefix + '8');
    const saved = page.waitForResponse((response) => isMemoSave(response.request()));
    await input.press('Tab');
    expect((await saved).ok()).toBe(true);
    await page.reload();
    await expect(edit).toContainText(prefix + '8');
  } finally {
    await closeContexts(opened);
  }
});
